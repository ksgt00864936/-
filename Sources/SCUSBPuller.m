#import "SCUSBPuller.h"
#import "SCPanel.h"
#import "SCFrameStore.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <unistd.h>
#import <errno.h>

static BOOL SCReadExact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n <= 0) return NO;
        got += (size_t)n;
    }
    return YES;
}

/* 取手机当前局域网 IP，显示在面板上，方便电脑端手动填地址 */
static NSString *SCLocalIP(void) {
    NSString *fallback = nil;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0 || !list) return @"?";
    for (struct ifaddrs *it = list; it; it = it->ifa_next) {
        if (!it->ifa_addr || it->ifa_addr->sa_family != AF_INET) continue;
        NSString *name = [NSString stringWithUTF8String:it->ifa_name ?: ""];
        if (!name.length || [name isEqualToString:@"lo0"]) continue;
        struct sockaddr_in *sin = (struct sockaddr_in *)it->ifa_addr;
        NSString *ip = [NSString stringWithUTF8String:inet_ntoa(sin->sin_addr)];
        if ([name hasPrefix:@"en"] || [name hasPrefix:@"bridge"]) {
            freeifaddrs(list);
            return ip;
        }
        if (!fallback) fallback = ip;
    }
    freeifaddrs(list);
    return fallback ?: @"?";
}

@implementation SCUSBPuller {
    dispatch_queue_t _ioQueue;
    dispatch_queue_t _controlQueue;
    int _listenFD;
    int _clientFD;
    uintptr_t _generation;
    BOOL _running;
    BOOL _connected;
    BOOL _stopRequested;
    BOOL _gotVideoConfig;
    BOOL _gotAudioConfig;
    uint32_t _lastVideoSeq;
    uint32_t _lastAudioSeq;
    BOOL _hasVideoSeq;
    BOOL _hasAudioSeq;
    CFTimeInterval _lastKeepaliveAt;
    CFTimeInterval _lastHealthAt;
    long long _videoPackets;
    long long _audioPackets;
    NSString *_lastErrorText;
}

- (instancetype)initWithPort:(uint16_t)port {
    if ((self = [super init])) {
        _listenPort = port ?: SC_DEFAULT_PORT;
        _ioQueue = dispatch_queue_create("com.sycan.usb.io", DISPATCH_QUEUE_SERIAL);
        _controlQueue = dispatch_queue_create("com.sycan.usb.control", DISPATCH_QUEUE_SERIAL);
        _listenFD = -1;
        _clientFD = -1;
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (BOOL)isRunning { return _running; }
- (BOOL)isConnected { return _connected; }

#pragma mark - 收发

- (void)publishConnected:(BOOL)connected reason:(NSString *)reason {
    if (_connected == connected) return;
    _connected = connected;
    SC_LOG(@"[USB] %@ %@", connected ? @"sender connected" : @"sender disconnected", reason ?: @"");
    SCUSBStateCallback cb = self.onStateChanged;
    if (cb) dispatch_async(dispatch_get_main_queue(), ^{ cb(connected, reason); });
}

- (void)closeClientIfCurrent:(int)fd {
    if (_clientFD == fd) {
        if (fd >= 0) close(fd);
        _clientFD = -1;
        _gotVideoConfig = NO;
        _gotAudioConfig = NO;
        _hasVideoSeq = NO;
        _hasAudioSeq = NO;
        [self publishConnected:NO reason:@"socket closed"];
    }
}

- (void)closeListenerIfCurrent:(int)fd {
    if (_listenFD == fd) {
        if (fd >= 0) close(fd);
        _listenFD = -1;
    }
}

- (void)start {
    if (_running) return;
    _running = YES;
    _stopRequested = NO;
    _generation++;
    if (_decoder) [_decoder flush];
    uintptr_t gen = _generation;

    SC_LOG(@"[USB] start port=%u decoder=%@", self->_listenPort, _decoder ? @"yes" : @"nil");
    SCStep(@"⑦ 提交监听线程 port=%u", self->_listenPort);

    dispatch_async(_ioQueue, ^{
        @try {
            [self listenLoopForGeneration:gen];
        } @catch (NSException *e) {
            SC_LOG(@"[USB] listener exception name=%@ reason=%@", e.name, e.reason);
            SCStep(@"⑦-b 监听线程异常：%@", e.reason);
        }
    });
}

- (void)stop {
    _stopRequested = YES;
    _running = NO;
    _generation++;
    int lfd = _listenFD, cfd = _clientFD;
    _listenFD = -1;
    _clientFD = -1;
    if (cfd >= 0) {
        send(cfd, "VCU1\x01\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", 24, MSG_DONTWAIT);
        shutdown(cfd, SHUT_RDWR);
        close(cfd);
    }
    if (lfd >= 0) {
        shutdown(lfd, SHUT_RDWR);
        close(lfd);
    }
    [self publishConnected:NO reason:@"stopped"];
    SC_LOG(@"[USB] stopped");
}

- (void)listenLoopForGeneration:(uintptr_t)gen {
    while (!_stopRequested && gen == _generation) {
        SCStep(@"⑧ 创建 socket");
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            SC_LOG(@"[USB] USB listener socket failed errno=%d", errno);
            SCStep(@"⑧-a socket 失败 errno=%d", errno);
            break;
        }
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port = htons(_listenPort);
        /* 关键修复：必须绑 0.0.0.0（INADDR_ANY）。
         * 之前是 htonl(INADDR_LOOPBACK)=127.0.0.1，只有手机自己连得上，
         * 电脑端（Wi-Fi / USB 共享网络）永远连不进来 → 一直停在"已监听、等待连接"、没画面。 */
        addr.sin_addr.s_addr = htonl(INADDR_ANY);

        SCStep(@"⑨ bind:0.0.0.0:%u", _listenPort);
        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            SC_LOG(@"[USB] USB listen failed errno=%d", errno);
            SCStep(@"⑨-a bind 失败 errno=%d（端口被占用？）", errno);
            close(fd);
            break;
        }
        if (listen(fd, 4) != 0) {
            SC_LOG(@"[USB] listen() failed errno=%d", errno);
            SCStep(@"⑨-b listen 失败 errno=%d", errno);
            close(fd);
            break;
        }
        _listenFD = fd;
        SCStep(@"⑩ 已监听 %@:%u，等电脑连", SCLocalIP(), _listenPort);

        while (!_stopRequested && gen == _generation) {
            struct sockaddr_in peer;
            socklen_t plen = sizeof(peer);
            int cfd = accept(fd, (struct sockaddr *)&peer, &plen);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                break;
            }
            int one = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            _clientFD = cfd;
            [self publishConnected:YES reason:@"accepted"];
            SCStep(@"⑪ 已接受连接");
            [self receiveClient:cfd generation:gen];
            [self closeClientIfCurrent:cfd];
            if (_stopRequested) break;
        }
        [self closeListenerIfCurrent:fd];
    }
}

- (void)receiveClient:(int)fd generation:(uintptr_t)gen {
    _hasVideoSeq = NO;
    _hasAudioSeq = NO;

    while (!_stopRequested && gen == _generation && _clientFD == fd) {
        uint8_t header[SC_HEADER_LEN];
        if (!SCReadExact(fd, header, SC_HEADER_LEN)) {
            [self closeClientIfCurrent:fd];
            break;
        }
        if (memcmp(header, SC_USB_MAGIC, 4) != 0 || header[4] != 1) {
            SC_LOG(@"[USB] bad protocol header");
            [self closeClientIfCurrent:fd];
            break;
        }
        const uint8_t type = header[5];
        const uint16_t flags = SCReadBE16(header + 6);
        const uint32_t len = SCReadBE32(header + 8);
        const uint32_t seq = SCReadBE32(header + 12);
        const uint64_t ptsUS = SCReadBE64(header + 16);
        (void)flags;

        const uint32_t limit = (type == SCVcuTypeVideoConfig || type == SCVcuTypeAudioConfig)
                                  ? SC_MAX_CONFIG_PAYLOAD : SC_MAX_PAYLOAD;
        if (len > limit) {
            SC_LOG(@"[USB] payload too large type=%u len=%u", type, len);
            [self closeClientIfCurrent:fd];
            break;
        }
        if (type == SCVcuTypeBye) {
            [self closeClientIfCurrent:fd];
            break;
        }

        NSMutableData *payload = [NSMutableData dataWithLength:len ?: 1];
        if (len && !SCReadExact(fd, payload.mutableBytes, len)) {
            [self closeClientIfCurrent:fd];
            break;
        }
        [self handleType:type sequence:seq ptsUS:ptsUS payload:payload];
    }
}

- (void)handleType:(uint8_t)type sequence:(uint32_t)seq ptsUS:(uint64_t)ptsUS payload:(NSData *)payload {
    switch (type) {
        case SCVcuTypeVideoConfig:
            _gotVideoConfig = YES;
            SC_LOG(@"[USB] video config ok bytes=%lu", (unsigned long)payload.length);
            [self.decoder feedVideoConfig:payload];
            break;

        case SCVcuTypeAudioConfig:
            _gotAudioConfig = YES;
            SC_LOG(@"[USB] audio config ok bytes=%lu", (unsigned long)payload.length);
            [self.decoder feedAudioConfig:payload];
            break;

        case SCVcuTypeVideoFrame: {
            _videoPackets++;
            if (_hasVideoSeq && seq != _lastVideoSeq + 1) {
                SC_LOG(@"[USB][GAP] video expected=%u got=%u", _lastVideoSeq + 1, seq);
                [self.decoder flush];
            }
            _hasVideoSeq = YES;
            _lastVideoSeq = seq;
            if (!_gotVideoConfig) { [self requestKeyframe]; break; }
            [self.decoder feedVideoFrame:payload ptsUS:ptsUS];
            break;
        }

        case SCVcuTypeAudioFrame: {
            _audioPackets++;
            if (_hasAudioSeq && seq != _lastAudioSeq + 1) {
                SC_LOG(@"[USB][GAP] audio expected=%u got=%u", _lastAudioSeq + 1, seq);
            }
            _hasAudioSeq = YES;
            _lastAudioSeq = seq;
            [self.decoder feedAudioFrame:payload ptsUS:ptsUS];
            break;
        }

        default:
            break;
    }
    [self logHealthIfNeeded];
}

- (void)sendKeepalive {
    CFTimeInterval now = CACurrentMediaTime();
    if (now - _lastKeepaliveAt < 2.0) return;
    _lastKeepaliveAt = now;
    int fd = _clientFD;
    if (fd < 0) return;
    uint8_t hdr[SC_HEADER_LEN] = { 0 };
    memcpy(hdr, SC_USB_MAGIC, 4);
    hdr[4] = 1;
    hdr[5] = 5;  /* keepalive */
    send(fd, hdr, sizeof(hdr), MSG_DONTWAIT);
}

- (void)requestKeyframe {
    int fd = _clientFD;
    if (fd < 0) return;
    uint8_t hdr[SC_HEADER_LEN] = { 0 };
    memcpy(hdr, SC_USB_MAGIC, 4);
    hdr[4] = 1;
    hdr[5] = 7;  /* request-keyframe，PC 端收到后强制 IDR */
    send(fd, hdr, sizeof(hdr), MSG_DONTWAIT);
    SC_LOG(@"[USB] keyframe requested");
}

- (void)logHealthIfNeeded {
    CFTimeInterval now = CACurrentMediaTime();
    if (now - _lastHealthAt < 5.0) return;
    _lastHealthAt = now;
    SC_LOG(@"[USB][HEALTH] video_packets=%lld audio_packets=%lld connected=%d",
           _videoPackets, _audioPackets, _connected);
    /* 把链路计数直接写到面板上，连上了但没画面时一眼能看出卡在哪一段 */
    SCFrameStore *st = [SCFrameStore shared];
    SCStep(@"链路 连=%d 视频包=%lld 音频包=%lld 注入=%ld/%ld",
           _connected ? 1 : 0, _videoPackets, _audioPackets,
           (long)st.injectHits, (long)st.injectFails);
}

- (NSString *)lastError { return _lastErrorText ?: @""; }

@end
