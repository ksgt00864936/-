#import "SCPipeline.h"
#import "SCConfig.h"
#import "SCUSBPuller.h"
#import "SCRTSPPuller.h"
#import "SCDecoder.h"
#import "SCFrameStore.h"
#import "SCAudioStore.h"
#import "SCPanel.h"
#import <unistd.h>

@implementation SCPipeline {
    SCConfig *_config;
    SCUSBPuller *_usb;
    SCRTSPPuller *_rtsp;
    SCDecoder *_decoder;
    dispatch_queue_t _q;
    BOOL _connected;
    NSString *_sourceTitle;
    NSString *_streamError;
    BOOL _started;
    NSTimer *_reloadTimer;
}

+ (instancetype)shared {
    static SCPipeline *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [SCPipeline new];
        [inst setup];
    });
    return inst;
}

- (void)setup {
    _q = dispatch_queue_create("com.sycan.pipeline", DISPATCH_QUEUE_SERIAL);
    _config = [SCConfig shared];

    _decoder = [SCDecoder new];
    __weak typeof(self) weakSelf = self;
    _decoder.onVideoFrame = ^(CVPixelBufferRef pb, CMTime pts) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        SCFrameStore *store = [SCFrameStore shared];
        store.rotation = strongSelf->_config.rotation;
        store.mirrored = strongSelf->_config.mirrored;
        [store updatePixelBuffer:pb presentationTime:pts];
    };
    _decoder.onAudioFrame = ^(NSData *pcm, UInt32 rate, UInt32 chans, CMTime pts) {
        [[SCAudioStore shared] pushPCM:pcm sampleRate:rate channels:chans pts:pts];
    };
    _decoder.onError = ^(NSString *reason) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_streamError = [reason copy];
        SC_LOG(@"[PIPE] decoder: %@", reason);
    };

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    SCDarwinReloadCallback,
                                    CFSTR(SC_NOTIFY_RELOAD),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}

static void SCDarwinReloadCallback(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                   const void *object, CFDictionaryRef userInfo) {
    SCPipeline *p = (__bridge SCPipeline *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{ [p reloadConfig]; });
}

- (void)dealloc {
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       CFSTR(SC_NOTIFY_RELOAD), NULL);
}

#pragma mark - 状态

- (BOOL)shouldInject {
    if (!_config.enabled) return NO;
    if (!_config.hasConfiguredSource) return NO;
    if (_config.transport == SCTransportUSB) return _connected && [[SCFrameStore shared] hasFrame];
    if (_config.transport == SCTransportRTSP) return _connected && [[SCFrameStore shared] hasFrame];
    if (_config.transport == SCTransportFile || _config.transport == SCTransportAlbum) {
        return _connected && [[SCFrameStore shared] hasFrame];
    }
    return NO;
}

- (BOOL)shouldInjectAudio {
    if (_config.muted) return NO;
    if (!_config.enabled) return NO;
    return [self shouldInject];
}

- (BOOL)isTransportConnected { return _connected; }
- (NSString *)transportName { return [_config transportName]; }

- (NSString *)statusLine {
    if (!_config.enabled) return @"已关闭";
    if (![ _config hasConfiguredSource]) return @"未配置源";
    if (_streamError.length) return _streamError;
    if (!_connected) {
        switch (_config.transport) {
            case SCTransportUSB: return @"等待电脑连接";
            case SCTransportRTSP: return @"连接中…";
            case SCTransportFile: return @"打开文件中…";
            case SCTransportAlbum: return @"打开相册视频…";
        }
    }
    if (![[SCFrameStore shared] hasFrame]) return @"等待首帧";
    return @"已推送";
}

- (void)setTransportConnected:(BOOL)connected source:(NSString *)source {
    _connected = connected;
    _sourceTitle = [source copy];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"com.sycan.state" object:nil];
}

#pragma mark - 生命周期

- (void)start {
    if (_started) return;
    _started = YES;
    [self reloadConfig];
}

- (void)stop {
    _started = NO;
    [_usb stop];
    [_rtsp stop];
    _usb = nil;
    _rtsp = nil;
    _connected = NO;
    [[SCAudioStore shared] stop];
    SC_LOG(@"[PIPE] stopped");
}

- (void)reloadConfig {
    [_config reload];

    [_usb stop]; _usb = nil;
    [_rtsp stop]; _rtsp = nil;
    [[SCAudioStore shared] stop];
    _streamError = nil;
    _connected = NO;

    /* 帧仓库参数 */
    SCFrameStore *store = [SCFrameStore shared];
    store.rotation = _config.rotation;
    store.mirrored = _config.mirrored;

    if (!_config.enabled) {
        SC_LOG(@"[PIPE] disabled, injection off");
        return;
    }

    __weak typeof(self) weakSelf = self;

    SCStep(@"④ 传输=%@", [_config transportName]);

    @try {
    switch (_config.transport) {
        case SCTransportUSB: {
            SCStep(@"⑤ 创建监听器");
            _usb = [[SCUSBPuller alloc] initWithPort:_config.port ?: SC_DEFAULT_PORT];
            _usb.decoder = _decoder;
            _usb.onStateChanged = ^(BOOL connected, NSString *reason) {
                [weakSelf setTransportConnected:connected source:@"USB"];
            };
            SCStep(@"⑥ 启动监听");
            [_usb start];
            break;
        }
        case SCTransportRTSP: {
            NSString *url = [_config pullURL];
            if (!url.length) { _streamError = @"RTSP 地址为空"; break; }
            _rtsp = [[SCRTSPPuller alloc] initWithURL:url];
            _rtsp.decoder = _decoder;
            _rtsp.onStateChanged = ^(BOOL connected, NSString *reason) {
                [weakSelf setTransportConnected:connected source:@"RTSP"];
            };
            [_rtsp start];
            break;
        }
        case SCTransportFile:
        case SCTransportAlbum: {
            if (![ _config hasConfiguredSource]) { _streamError = @"文件不存在"; break; }
            [self playLocalFile:_config.localPath];
            break;
        }
    }
    } @catch (NSException *e) {
        SC_LOG(@"[PIPE] reload exception name=%@ reason=%@", e.name, e.reason);
        _streamError = [NSString stringWithFormat:@"%@ 启动失败：%@",
                        [_config transportName], e.reason ?: e.name];
    }
    SC_LOG(@"[PIPE] reload transport=%@ inject=%d", [_config transportName], _config.enabled);
}

- (void)setLocalPath:(NSString *)path {
    _config.localPath = path ?: @"";
    [_config save];
    [self reloadConfig];
}

#pragma mark - 本地文件

- (void)playLocalFile:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    AVAsset *asset = [AVAsset assetWithURL:url];

    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:NULL];
    AVAssetTrack *vtrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!vtrack || !reader) {
        _streamError = @"无视频轨道";
        return;
    }
    NSDictionary *outSettings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
    };
    AVAssetReaderTrackOutput *vout = [[AVAssetReaderTrackOutput alloc] initWithTrack:vtrack
                                                                     outputSettings:outSettings];
    vout.alwaysCopiesSampleData = NO;
    [reader addOutput:vout];

    AVAssetTrack *atrack = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    AVAssetReaderTrackOutput *aout = nil;
    if (atrack && !_config.muted) {
        AudioChannelLayout layout = { .mChannelLayoutTag = kAudioChannelLayoutTag_Stereo };
        NSDictionary *asettings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVLinearPCMBitDepthKey: @16,
            AVLinearPCMIsFloatKey: @NO,
            AVLinearPCMIsBigEndianKey: @NO,
            AVNumberOfChannelsKey: @2,
            AVSampleRateKey: @44100,
            AVChannelLayoutKey: [NSData dataWithBytes:&layout length:sizeof(layout)],
        };
        aout = [[AVAssetReaderTrackOutput alloc] initWithTrack:atrack outputSettings:asettings];
        aout.alwaysCopiesSampleData = NO;
        [reader addOutput:aout];
    }

    if (![reader startReading]) {
        _streamError = @"读取失败";
        return;
    }
    [self setTransportConnected:YES source:path.lastPathComponent];

    SCFrameStore *store = [SCFrameStore shared];
    SCAudioStore *astore = [SCAudioStore shared];
    dispatch_async(_q, ^{
        while (reader.status == AVAssetReaderStatusReading) {
            CMSampleBufferRef sb = [vout copyNextSampleBuffer];
            if (sb) {
                CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                if (pb) [store updatePixelBuffer:pb presentationTime:pts];
                CFRelease(sb);
            }
            CMSampleBufferRef asb = aout ? [aout copyNextSampleBuffer] : NULL;
            if (asb) {
                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(asb);
                if (bb) {
                    size_t len = 0;
                    char *data = NULL;
                    CMBlockBufferGetDataPointer(bb, 0, NULL, &len, &data);
                    if (data && len) {
                        NSData *pcm = [NSData dataWithBytes:data length:len];
                        [astore pushPCM:pcm sampleRate:44100 channels:2
                                    pts:CMSampleBufferGetPresentationTimeStamp(asb)];
                    }
                }
                CFRelease(asb);
            }
            if (!sb && !asb) {
                usleep(10 * 1000);
                if (reader.status != AVAssetReaderStatusReading) break;
            } else {
                usleep(5 * 1000);   /* 本地文件推得太快没意义，按帧节流 */
            }
        }
        [reader cancelReading];
        // 循环播放
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self->_config.enabled &&
                (self->_config.transport == SCTransportFile || self->_config.transport == SCTransportAlbum)) {
                [self playLocalFile:path];
            }
        });
    });
}

- (void)captureSessionDidStart {
    SC_LOG(@"[PIPE] capture session started");
    [self start];
}

- (void)captureSessionWillStop {
    SC_LOG(@"[PIPE] capture session stopping");
}

@end
