#import "SCRTSPPuller.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <netdb.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>

enum { SCChannelVideoRTP = 0, SCChannelVideoRTCP = 1, SCChannelAudioRTP = 2, SCChannelAudioRTCP = 3 };

@implementation SCRTSPPuller {
    NSString *_url;
    NSString *_host;
    uint16_t _port;
    NSString *_path;
    dispatch_queue_t _io;
    int _sock;
    int _cseq;
    BOOL _running;
    BOOL _stopRequested;
    uintptr_t _gen;
    NSString *_sessionId;
    NSData *_sps, *_pps, *_asc;
    long long _frames;
    CFTimeInterval _lastKeepalive;
    NSMutableData *_rx;
    NSMutableData *_packetBuf;   /* 累积一个 access unit 的 AVCC NAL */
    NSMutableData *_fuBuffer;    /* FU-A 分片缓冲 */
    BOOL _gotVideoSeq;
    BOOL _gotAudioSeq;
    uint16_t _lastVideoSeq, _lastAudioSeq;
    NSUInteger _videoSizeLength;
}

- (instancetype)initWithURL:(NSString *)url {
    if ((self = [super init])) {
        _url = [url copy];
        _io = dispatch_queue_create("com.sycan.rtsp.io", DISPATCH_QUEUE_SERIAL);
        _sock = -1;
        _cseq = 0;
        _rx = [NSMutableData data];
        _videoSizeLength = 4;
        [self parseURL];
    }
    return self;
}

- (void)dealloc { [self stop]; }

- (BOOL)isRunning { return _running; }
- (long long)decodedFrames { return _frames; }

- (void)parseURL {
    /* rtsp://host:port/path */
    NSString *u = _url;
    if (![u.lowercaseString hasPrefix:@"rtsp://"]) return;
    NSString *rest = [u substringFromIndex:7];
    NSRange slash = [rest rangeOfString:@"/"];
    NSString *hostPort = slash.location == NSNotFound ? rest : [rest substringToIndex:slash.location];
    _path = slash.location == NSNotFound ? @"/" : [rest substringFromIndex:slash.location];

    NSRange colon = [hostPort rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.location != NSNotFound) {
        _host = [hostPort substringToIndex:colon.location];
        _port = (uint16_t)[[hostPort substringFromIndex:colon.location + 1] integerValue];
    } else {
        _host = hostPort;
        _port = 554;
    }
    if (!_port) _port = 554;
    SC_LOG(@"[RTSP] target %@:%u%@", _host, _port, _path);
}

- (int)connectTCP {
    struct addrinfo hints = { 0 }, *res = NULL;
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    char portStr[8];
    snprintf(portStr, sizeof(portStr), "%u", _port);
    if (getaddrinfo(_host.UTF8String, portStr, &hints, &res) != 0 || !res) {
        SC_LOG(@"[RTSP] resolve failed for %@", _host);
        return -1;
    }
    int fd = socket(res->ai_family, res->ai_socktype, 0);
    if (fd < 0) { freeaddrinfo(res); return -1; }
    if (connect(fd, res->ai_addr, res->ai_addrlen) != 0) {
        SC_LOG(@"[RTSP] connect failed errno=%d", errno);
        close(fd);
        freeaddrinfo(res);
        return -1;
    }
    freeaddrinfo(res);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    return fd;
}

- (void)start {
    if (_running) return;
    _running = YES;
    _stopRequested = NO;
    _gen++;
    uintptr_t gen = _gen;
    dispatch_async(_io, ^{ [self pullLoopGeneration:gen]; });
}

- (void)stop {
    _stopRequested = YES;
    _running = NO;
    _gen++;
    int fd = _sock;
    _sock = -1;
    if (fd >= 0) { shutdown(fd, SHUT_RDWR); close(fd); }
    if (_onStateChanged) _onStateChanged(NO, @"stopped");
}

#pragma mark - RTSP 文本

- (BOOL)writeAll:(NSData *)data {
    int fd = _sock;
    if (fd < 0) return NO;
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    while (left) {
        ssize_t n = send(fd, p, left, 0);
        if (n <= 0) return NO;
        p += n;
        left -= (size_t)n;
    }
    return YES;
}

- (BOOL)sendRequest:(NSString *)method url:(NSString *)url extra:(NSString *)extra {
    NSMutableString *req = [NSMutableString string];
    [req appendFormat:@"%@ %@ RTSP/1.0\r\n", method, url];
    [req appendFormat:@"CSeq: %d\r\n", ++_cseq];
    [req appendString:@"User-Agent: sycan/1.0 (RTSP interleaved)\r\n"];
    if (_sessionId.length) [req appendFormat:@"Session: %@\r\n", _sessionId];
    if (extra.length) [req appendString:extra];
    [req appendString:@"\r\n"];
    BOOL ok = [self writeAll:[req dataUsingEncoding:NSUTF8StringEncoding]];
    SC_TRACE(@"[RTSP] >> %@", [req stringByReplacingOccurrencesOfString:@"\r\n" withString:@" | "]);
    return ok;
}

/* 读一个 RTSP 响应，返回 headers 字典 + body，同时把 interleaved 数据丢给 handleInterleaved */
- (BOOL)readResponse:(NSMutableDictionary *)headers body:(NSMutableData *)body {
    NSMutableString *head = [NSMutableString string];
    uint8_t c;
    int fd = _sock;
    while (fd == _sock && !_stopRequested) {
        ssize_t n = recv(fd, &c, 1, 0);
        if (n <= 0) return NO;
        if (c == '$') {
            /* interleaved 帧插在中间，先处理 */
            uint8_t hdr[3];
            if (recv(fd, hdr, 3, MSG_WAITALL) != 3) return NO;
            uint16_t len = (hdr[1] << 8) | hdr[2];
            NSMutableData *pkt = [NSMutableData dataWithLength:len];
            if (len && recv(fd, pkt.mutableBytes, len, MSG_WAITALL) != len) return NO;
            [self handleInterleaved:hdr[0] data:pkt];
            continue;
        }
        [head appendFormat:@"%c", c];
        if ([head hasSuffix:@"\r\n\r\n"]) break;
    }
    if (![head hasSuffix:@"\r\n\r\n"]) return NO;

    NSArray *lines = [head componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) return NO;
    SC_TRACE(@"[RTSP] << %@", lines[0]);
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *k = [[line substringToIndex:colon.location] lowercaseString];
        NSString *v = [[line substringFromIndex:colon.location + 1]
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        headers[k] = v;
    }
    NSInteger clen = [headers[@"content-length"] integerValue];
    if (clen > 0 && clen < 1 << 20) {
        [body setLength:0];
        [body setLength:clen];
        if (recv(_sock, body.mutableBytes, clen, MSG_WAITALL) != clen) return NO;
    }
    return YES;
}

#pragma mark - SDP

- (BOOL)parseSDP:(NSString *)sdp baseURL:(NSString **)baseURL {
    NSArray *lines = [sdp componentsSeparatedByString:@"\n"];
    NSString *videoControl = nil, *audioControl = nil;
    NSString *curMedia = nil;
    for (NSString *raw in lines) {
        NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        if ([l hasPrefix:@"m="]) {
            curMedia = [l substringFromIndex:2];
            if ([curMedia hasPrefix:@"video"]) curMedia = @"video";
            else if ([curMedia hasPrefix:@"audio"]) curMedia = @"audio";
            else curMedia = nil;
        } else if ([l hasPrefix:@"a=control:"]) {
            NSString *c = [l substringFromIndex:10];
            if ([curMedia isEqualToString:@"video"]) videoControl = c;
            else if ([curMedia isEqualToString:@"audio"]) audioControl = c;
            else if (!videoControl) videoControl = c;
        } else if ([l hasPrefix:@"a=rtpmap:"] && [curMedia isEqualToString:@"audio"]) {
            SC_TRACE(@"[RTSP] audio rtpmap %@", l);
        } else if ([l hasPrefix:@"a=fmtp:"]) {
            NSString *fmtp = [l substringFromIndex:7];
            if ([fmtp containsString:@"sprop-parameter-sets="]) {
                NSRange r = [fmtp rangeOfString:@"sprop-parameter-sets="];
                NSString *val = [fmtp substringFromIndex:NSMaxRange(r)];
                NSString *pair = [val componentsSeparatedByString:@";"].firstObject;
                NSArray *parts = [pair componentsSeparatedByString:@","];
                if (parts.count >= 2) {
                    _sps = [[NSData alloc] initWithBase64EncodedString:parts[0] options:0];
                    _pps = [[NSData alloc] initWithBase64EncodedString:parts[1] options:0];
                }
            }
            if ([fmtp containsString:@"config="]) {
                NSRange r = [fmtp rangeOfString:@"config="];
                NSString *val = [fmtp substringFromIndex:NSMaxRange(r)];
                NSString *hex = [val componentsSeparatedByString:@";"].firstObject;
                NSMutableData *d = [NSMutableData data];
                for (NSUInteger i = 0; i + 1 < hex.length; i += 2) {
                    unsigned int b = 0;
                    sscanf([[hex substringWithRange:NSMakeRange(i, 2)] UTF8String], "%2x", &b);
                    uint8_t byte = (uint8_t)b;
                    [d appendBytes:&byte length:1];
                }
                if (d.length) _asc = d;
            }
        }
    }
    if (videoControl) *baseURL = videoControl;
    SC_LOG(@"[RTSP] SDP sps=%lu pps=%lu asc=%lu control=%@ audio=%@",
           (unsigned long)_sps.length, (unsigned long)_pps.length,
           (unsigned long)_asc.length, videoControl ?: @"-", audioControl ?: @"-");
    return YES;
}

#pragma mark - 主循环

- (void)pullLoopGeneration:(uintptr_t)gen {
    while (!_stopRequested && gen == _gen) {
        [self connectOnce:gen];
        if (_stopRequested || gen != _gen) break;
        [NSThread sleepForTimeInterval:1.0];
    }
}

- (void)connectOnce:(uintptr_t)gen {
    int fd = [self connectTCP];
    if (fd < 0) return;
    _sock = fd;

    NSMutableDictionary *h = [NSMutableDictionary dictionary];
    NSMutableData *body = [NSMutableData data];

    /* 注意：这些 __strong 变量必须声明在任何 goto 之前，否则 ARC 不允许跳过初始化 */
    NSString *vTransport = @"RTP/AVP/TCP;unicast;interleaved=0-1";
    NSString *vURL = _url;
    NSString *aTransport = @"RTP/AVP/TCP;unicast;interleaved=2-3";

    if (![self sendRequest:@"OPTIONS" url:_url extra:nil]) { goto fail; }
    if (![self readResponse:h body:body]) { goto fail; }

    [h removeAllObjects];
    if (![self sendRequest:@"DESCRIBE" url:_url
                     extra:@"Accept: application/sdp\r\n"]) { goto fail; }
    if (![self readResponse:h body:body]) { goto fail; }
    {
        NSString *sdp = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
        NSString *ctrl = nil;
        [self parseSDP:sdp baseURL:&ctrl];
        if (_sps && _pps) {
            NSMutableData *avcc = [NSMutableData data];
            const uint8_t *spsB = (const uint8_t *)_sps.bytes;
            uint8_t hdr[6] = { 1, spsB[1], spsB[2], spsB[3], 0xFF, 0xE1 };
            [avcc appendBytes:hdr length:6];
            uint8_t l16[2] = { (uint8_t)(_sps.length >> 8), (uint8_t)_sps.length };
            [avcc appendBytes:l16 length:2];
            [avcc appendData:_sps];
            uint8_t numPPS = 1;
            [avcc appendBytes:&numPPS length:1];
            [avcc appendBytes:l16 length:2];
            [avcc appendData:_pps];
            [self.decoder feedVideoConfig:avcc];
        }
        if (_asc.length) [self.decoder feedAudioConfig:_asc];
        /* session 复用 control 路径的父级 */
        if (ctrl.length && ![ctrl hasPrefix:@"rtsp://"]) {
            NSString *base = [ctrl hasPrefix:@"*"] ? _url : ctrl;
            (void)base;
        }
    }

    [h removeAllObjects];
    if (![self sendRequest:@"SETUP" url:vURL
                     extra:[NSString stringWithFormat:@"Transport: %@\r\n", vTransport]]) { goto fail; }
    if (![self readResponse:h body:body]) { goto fail; }
    if (h[@"session"]) {
        _sessionId = [h[@"session"] componentsSeparatedByString:@";"].firstObject;
    }

    /* 音频通道（很多 OBS 场景推流没有音频，失败就继续纯视频） */
    [h removeAllObjects];
    if ([self sendRequest:@"SETUP" url:vURL
                    extra:[NSString stringWithFormat:@"Transport: %@\r\n", aTransport]]) {
        NSMutableDictionary *ah = [NSMutableDictionary dictionary];
        NSMutableData *ab = [NSMutableData data];
        if ([self readResponse:ah body:ab] && ah[@"session"]) {
            SC_LOG(@"[RTSP] audio SETUP ok ch=2");
        } else {
            SC_LOG(@"[RTSP] audio SETUP rejected; continue video-only");
        }
    }

    [h removeAllObjects];
    if (![self sendRequest:@"PLAY" url:_url extra:@"Range: npt=0.000-\r\n"]) { goto fail; }
    if (![self readResponse:h body:body]) { goto fail; }

    SC_LOG(@"[RTSP] PLAY ok session=%@", _sessionId ?: @"-");
    if (_onStateChanged) dispatch_async(dispatch_get_main_queue(), ^{ self.onStateChanged(YES, @"rtsp playing"); });

    /* 读循环：interleaved 包永远不会结束 */
    while (!_stopRequested && gen == _gen && _sock == fd) {
        uint8_t dollar;
        ssize_t n = recv(fd, &dollar, 1, 0);
        if (n <= 0) {
            [self readLoopDidEnd];
            break;
        }
        if (dollar != '$') continue;
        uint8_t hdr[3];
        if (recv(fd, hdr, 3, MSG_WAITALL) != 3) { [self readLoopDidEnd]; break; }
        uint16_t len = (hdr[1] << 8) | hdr[2];
        if ((uint32_t)len > SC_MAX_PAYLOAD) { [self readLoopDidEnd]; break; }
        NSMutableData *pkt = [NSMutableData dataWithLength:len];
        if (len && recv(fd, pkt.mutableBytes, len, MSG_WAITALL) != len) { [self readLoopDidEnd]; break; }
        [self handleInterleaved:hdr[0] data:pkt];
    }
    return;

fail:
    SC_LOG(@"[RTSP] handshake failed");
    [self readLoopDidEnd];
}

- (void)readLoopDidEnd {
    if (_onStateChanged) dispatch_async(dispatch_get_main_queue(), ^{ self.onStateChanged(NO, @"rtsp disconnected"); });
    int fd = _sock;
    _sock = -1;
    if (fd >= 0) { shutdown(fd, SHUT_RDWR); close(fd); }
}

#pragma mark - RTP

- (void)handleInterleaved:(uint8_t)channel data:(NSData *)pkt {
    if (channel == SCChannelVideoRTP || channel == SCChannelAudioRTP) {
        [self handleRTP:pkt audio:(channel == SCChannelAudioRTP)];
    }
}

- (void)handleRTP:(NSData *)pkt audio:(BOOL)isAudio {
    const uint8_t *p = pkt.bytes;
    const NSUInteger n = pkt.length;
    if (n < 12) return;
    const uint8_t v = p[0] >> 6;
    if (v != 2) return;
    const BOOL padding = (p[0] >> 5) & 1;
    const BOOL extension = (p[0] >> 4) & 1;
    const uint8_t csrcCount = p[0] & 0x0F;
    const BOOL marker = (p[1] >> 7) & 1;
    const uint8_t pt = p[1] & 0x7F;
    const uint16_t seq = (p[2] << 8) | p[3];
    (void)seq;
    const uint32_t ts = SCReadBE32(p + 4);

    NSUInteger off = 12 + 4 * csrcCount;
    if (extension) {
        if (off + 4 > n) return;
        NSUInteger elen = ((p[off + 2] << 8) | p[off + 3]);
        off += 4 + 4 * elen;
    }
    if (off >= n) return;
    NSUInteger end = n;
    if (padding) {
        NSUInteger pad = p[n - 1];
        if (pad > end - off) return;
        end -= pad;
    }

    if (isAudio) {
        /* 音频：不组帧，直接交给 AAC 解码器（一包一帧或 LATM 均由解码器处理） */
        NSData *frame = [pkt subdataWithRange:NSMakeRange(off, end - off)];
        [self.decoder feedAudioFrame:frame ptsUS:(uint64_t)ts * 1000000ull / 44100ull];
        return;
    }

    /* 视频：H.264 RTP 负载 -> 单 NAL 或 FU-A 分片 */
    const uint8_t nalHeader = p[off];
    const uint8_t nalType = nalHeader & 0x1F;

    if (pt == 96 && nalType == 28) { /* FU-A */
        if (end - off < 2) return;
        const uint8_t fuHeader = p[off + 1];
        const BOOL start = (fuHeader >> 7) & 1;
        const BOOL fuEnd = (fuHeader >> 6) & 1;
        const uint8_t fuNal = fuHeader & 0x1F;
        if (start) {
            _fuBuffer = [NSMutableData data];
            uint8_t hdr = (nalHeader & 0xE0) | fuNal;
            [_fuBuffer appendBytes:&hdr length:1];
            [_fuBuffer appendBytes:p + off + 2 length:end - off - 2];
        } else if (_fuBuffer) {
            [_fuBuffer appendBytes:p + off + 2 length:end - off - 2];
        }
        if (fuEnd && _fuBuffer) {
            [self handleH264NAL:_fuBuffer ts:ts marker:marker];
            _fuBuffer = nil;
        }
        return;
    }

    if (pt == 96 && nalType == 24) { /* STAP-A */
        NSUInteger i = off + 1;
        while (i + 2 <= end) {
            NSUInteger len = (p[i] << 8) | p[i + 1];
            i += 2;
            if (i + len > end) break;
            [self handleH264NAL:[pkt subdataWithRange:NSMakeRange(i, len)] ts:ts marker:marker];
            i += len;
        }
        return;
    }

    [self handleH264NAL:[pkt subdataWithRange:NSMakeRange(off, end - off)] ts:ts marker:marker];
}

- (void)handleH264NAL:(NSData *)nal ts:(uint32_t)ts marker:(BOOL)marker {
    if (!nal.length) return;
    const uint8_t *nb = (const uint8_t *)nal.bytes;
    const uint8_t nalType = nb[0] & 0x1F;
    if (nalType == 7) { _sps = nal; return; }
    if (nalType == 8) { _pps = nal; return; }

    if (!_packetBuf) _packetBuf = [NSMutableData data];
    uint32_t len = (uint32_t)nal.length;
    uint8_t lb[4] = { (uint8_t)(len >> 24), (uint8_t)(len >> 16), (uint8_t)(len >> 8), (uint8_t)len };
    [_packetBuf appendBytes:lb length:4];
    [_packetBuf appendData:nal];

    if (marker) {
        NSData *au = [_packetBuf copy];
        _packetBuf = nil;
        uint64_t ptsUS = (uint64_t)ts * 1000000ull / 90000ull;
        _frames++;
        [self.decoder feedVideoFrame:au ptsUS:ptsUS];
    }
}

- (void)requestKeyframe {
    /* 通过 RTCP PLI 反馈：额外开一个 udp 也要握手，这里退化为重连 */
    SC_LOG(@"[RTSP] keyframe request (reconnect)");
}

@end
