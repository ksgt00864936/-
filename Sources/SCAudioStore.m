#import "SCAudioStore.h"

#define SC_AUDIO_RING_MS 400
#define SC_AUDIO_RING_MAX_SAMPLES (48000 * 2 * 2 * 2)   /* 2 声道 int16，最多 2 秒 */

@implementation SCAudioStore {
    /* 环形缓冲：int16 interleaved */
    int16_t *_ring;
    size_t _ringCap;      /* 单位：sample（单个 int16） */
    size_t _writePos;
    size_t _readPos;
    size_t _count;
    NSLock *_lock;

    /* 输出参数（以外部流为准） */
    UInt32 _outRate;
    UInt32 _outChannels;

    /* 与视频的同步：播放侧从"最近视频 PTS"往前后取 */
    double _skewMs;
    CFTimeInterval _lastPushAt;
    long long _pushed;
    long long _dropped;
}

+ (instancetype)shared {
    static SCAudioStore *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [SCAudioStore new];
        [inst setup];
    });
    return inst;
}

- (void)setup {
    _lock = [NSLock new];
    _ringCap = SC_AUDIO_RING_MAX_SAMPLES;
    _ring = (int16_t *)calloc(_ringCap, sizeof(int16_t));
    _outRate = 44100;
    _outChannels = 2;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(audioSessionChanged:)
                                                 name:AVAudioSessionRouteChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(audioSessionChanged:)
                                                 name:AVAudioSessionMediaServicesWereResetNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_ring) free(_ring);
}

- (UInt32)inSampleRate { return _outRate; }
- (UInt32)inChannels { return _outChannels; }

- (void)audioSessionChanged:(NSNotification *)note {
    SC_LOG(@"[AUDIOPATH] session event %@", note.name);
}

#pragma mark - 写入

- (void)pushPCM:(NSData *)pcm16 sampleRate:(UInt32)rate channels:(UInt32)channels pts:(CMTime)pts {
    if (!pcm16.length || !channels) return;

    if (rate != _outRate || channels != _outChannels) {
        [_lock lock];
        _outRate = rate;
        _outChannels = channels;
        _writePos = _readPos = _count = 0;
        [_lock unlock];
        SC_LOG(@"[AUDIO] format %uHz ch=%u", rate, channels);
    }

    const size_t samples = pcm16.length / sizeof(int16_t);
    const int16_t *src = (const int16_t *)pcm16.bytes;

    [_lock lock];
    /* 满了就丢最旧的，保持低延迟 */
    if (_count + samples > _ringCap) {
        size_t drop = _count + samples - _ringCap;
        _readPos = (_readPos + drop) % _ringCap;
        _count -= drop;
        _dropped += drop / MAX(1, _outChannels);
    }
    size_t w = _writePos;
    for (size_t i = 0; i < samples; i++) {
        _ring[w] = src[i];
        w = (w + 1) % _ringCap;
    }
    _writePos = w;
    _count += samples;
    [_lock unlock];

    _pushed += samples / MAX(1, _outChannels);
    _lastPushAt = CACurrentMediaTime();
}

#pragma mark - 读取

- (BOOL)fillBuffer:(AVAudioPCMBuffer *)buffer requestTime:(AVAudioTime *)when {
    if (!buffer) return NO;

    const AVAudioFrameCount want = buffer.frameLength;
    if (!want) return NO;

    const UInt32 ch = buffer.format.channelCount;
    const BOOL isFloat = (buffer.format.commonFormat == AVAudioPCMFormatFloat32);
    if (_muted || !self.isActive) {
        /* 静音填零，避免抖音拿到未初始化的垃圾数据 */
        [self writeZerosInto:buffer frames:want];
        return NO;
    }

    [_lock lock];
    /* 通道不匹配时做最朴素的重采样/声道映射 */
    const UInt32 srcCh = _outChannels;
    size_t needSrcSamples = (size_t)want * srcCh;

    NSMutableData *tmp = nil;
    if (needSrcSamples > _count) {
        needSrcSamples = _count;
        tmp = [NSMutableData dataWithLength:needSrcSamples * sizeof(int16_t)];
        int16_t *dst = (int16_t *)tmp.mutableBytes;
        size_t r = _readPos;
        for (size_t i = 0; i < needSrcSamples; i++) {
            dst[i] = _ring[r];
            r = (r + 1) % _ringCap;
        }
        _readPos = r;
        _count -= needSrcSamples;
        [_lock unlock];
    } else {
        int16_t *dst = (int16_t *)malloc(needSrcSamples * sizeof(int16_t));
        size_t r = _readPos;
        for (size_t i = 0; i < needSrcSamples; i++) {
            dst[i] = _ring[r];
            r = (r + 1) % _ringCap;
        }
        _readPos = r;
        _count -= needSrcSamples;
        [_lock unlock];
        tmp = [NSMutableData dataWithBytesNoCopy:dst length:needSrcSamples * sizeof(int16_t) freeWhenDone:YES];
    }

    const int16_t *src = (const int16_t *)tmp.bytes;
    const size_t availFrames = needSrcSamples / srcCh;

    if (isFloat) {
        float *dstL = buffer.floatChannelData[0];
        float *dstR = ch > 1 ? buffer.floatChannelData[1] : NULL;
        for (size_t f = 0; f < want; f++) {
            const size_t sf = MIN(f, availFrames ? availFrames - 1 : 0);
            const int16_t l = availFrames ? src[sf * srcCh] : 0;
            const int16_t r = (srcCh > 1 && availFrames) ? src[sf * srcCh + 1] : l;
            dstL[f] = l / 32768.0f;
            if (dstR) dstR[f] = r / 32768.0f;
        }
    } else {
        int16_t *dstL = buffer.int16ChannelData[0];
        int16_t *dstR = ch > 1 ? buffer.int16ChannelData[1] : NULL;
        for (size_t f = 0; f < want; f++) {
            const size_t sf = MIN(f, availFrames ? availFrames - 1 : 0);
            const int16_t l = availFrames ? src[sf * srcCh] : 0;
            const int16_t r = (srcCh > 1 && availFrames) ? src[sf * srcCh + 1] : l;
            dstL[f] = l;
            if (dstR) dstR[f] = r;
        }
    }
    return YES;
}

- (void)writeZerosInto:(AVAudioPCMBuffer *)buffer frames:(AVAudioFrameCount)frames {
    const UInt32 ch = buffer.format.channelCount;
    if (buffer.format.commonFormat == AVAudioPCMFormatFloat32) {
        for (UInt32 c = 0; c < ch; c++)
            memset(buffer.floatChannelData[c], 0, frames * sizeof(float));
    } else if (buffer.int16ChannelData) {
        for (UInt32 c = 0; c < ch; c++)
            memset(buffer.int16ChannelData[c], 0, frames * sizeof(int16_t));
    }
}

- (void)stop {
    [_lock lock];
    _count = 0;
    _readPos = _writePos = 0;
    [_lock unlock];
    self.active = NO;
}

@end