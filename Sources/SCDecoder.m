#import "SCDecoder.h"

/* 前置声明：block 内部会用到 */
static void SCDecodeOutputCallback(void *refCon, void *sourceFrameRefCon, OSStatus status,
                                   VTDecodeInfoFlags infoFlags, CVImageBufferRef imageBuffer,
                                   CMTime pts, CMTime duration);
static CMSampleBufferRef SCCreateAccessUnitSampleBuffer(CMVideoFormatDescriptionRef fmt,
                                                        NSData *au,
                                                        NSArray<NSValue *> *ranges,
                                                        uint64_t ptsUS) CF_RETURNS_RETAINED;
static OSStatus SCAACInputProc(AudioConverterRef inAudioConverter, UInt32 *ioNumberDataPackets,
                               AudioBufferList *ioData,
                               AudioStreamPacketDescription **outDataPacketDescription,
                               void *inUserData);

@implementation SCDecoder {
    VTDecompressionSessionRef _vt;
    CMVideoFormatDescriptionRef _vfmt;
    NSData *_sps;
    NSData *_pps;

    AudioConverterRef _aconv;
    AudioStreamBasicDescription _inASBD;
    AudioStreamBasicDescription _outASBD;
    UInt32 _ascSizeLength;   /* ASC 里 sizelength，默认 13 */
    UInt32 _ascIndexLength;
    UInt32 _ascIndexDeltaLength;
    NSMutableData *_ascTail; /* 解码后剩下的 bit 流 */

    dispatch_queue_t _q;
    BOOL _waitingKeyframe;
    NSUInteger _consecutiveErrors;
    NSUInteger _vW, _vH;
    uint64_t _lastPtsUS;
    CMTime _ptsBase;
}

- (instancetype)init {
    if ((self = [super init])) {
        _q = dispatch_queue_create("com.sycan.decoder", DISPATCH_QUEUE_SERIAL);
        _ascSizeLength = 13;
        _ascIndexLength = 3;
        _ascIndexDeltaLength = 3;
        _ascTail = [NSMutableData data];
        _ptsBase = kCMTimeZero;
    }
    return self;
}

- (void)dealloc { [self invalidate]; }

- (BOOL)videoReady { return _vt != NULL && _vfmt != NULL; }
- (BOOL)audioReady { return _aconv != NULL; }
- (NSUInteger)videoWidth  { return _vW; }
- (NSUInteger)videoHeight { return _vH; }

#pragma mark - H.264 参数集

/* 从 Annex-B 里按 startcode 切 NAL，返回 (nalType -> NSData) */
static NSArray<NSData *> *SCSplitAnnexB(NSData *d) {
    NSMutableArray *out = [NSMutableArray array];
    const uint8_t *p = d.bytes;
    const NSUInteger n = d.length;
    NSInteger start = -1;
    NSUInteger i = 0;
    while (i + 3 < n) {
        if (p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1) {
            if (start >= 0) [out addObject:[d subdataWithRange:NSMakeRange(start, i - start)]];
            start = i + 3;
            i += 3;
        } else if (p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 0 && p[i + 3] == 1) {
            if (start >= 0) [out addObject:[d subdataWithRange:NSMakeRange(start, i - start)]];
            start = i + 4;
            i += 4;
        } else {
            i++;
        }
    }
    if (start >= 0 && (NSUInteger)start < n)
        [out addObject:[d subdataWithRange:NSMakeRange(start, n - start)]];
    return out;
}

/* avcC: [0]=1 profile compat level [4]=lengthSizeMinusOne [5]=numSPS ... */
static BOOL SCParseAVCC(NSData *avcC, NSData **sps, NSData **pps) {
    const uint8_t *p = avcC.bytes;
    const NSUInteger n = avcC.length;
    if (n < 7 || p[0] != 1) return NO;
    NSUInteger i = 5;
    NSUInteger numSPS = p[i++] & 0x1F;
    if (!numSPS) return NO;
    for (NSUInteger s = 0; s < numSPS; s++) {
        if (i + 2 > n) return NO;
        NSUInteger len = (p[i] << 8) | p[i + 1];
        i += 2;
        if (i + len > n) return NO;
        if (s == 0) *sps = [avcC subdataWithRange:NSMakeRange(i, len)];
        i += len;
    }
    if (i >= n) return NO;
    NSUInteger numPPS = p[i++];
    for (NSUInteger s = 0; s < numPPS; s++) {
        if (i + 2 > n) return NO;
        NSUInteger len = (p[i] << 8) | p[i + 1];
        i += 2;
        if (i + len > n) return NO;
        if (s == 0) *pps = [avcC subdataWithRange:NSMakeRange(i, len)];
        i += len;
    }
    return *sps && *pps;
}

- (BOOL)buildVideoSession {
    if (!_sps.length || !_pps.length) return NO;

    if (_vt) {
        VTDecompressionSessionInvalidate(_vt);
        CFRelease(_vt);
        _vt = NULL;
    }
    if (_vfmt) { CFRelease(_vfmt); _vfmt = NULL; }

    const uint8_t *params[2] = { _sps.bytes, _pps.bytes };
    const size_t sizes[2] = { _sps.length, _pps.length };
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        kCFAllocatorDefault, 2, params, sizes, 4, &_vfmt);
    if (st != noErr || !_vfmt) {
        SC_LOG(@"[VT] format desc failed %d", (int)st);
        return NO;
    }
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(_vfmt);
    _vW = dims.width;
    _vH = dims.height;

    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (id)kCVPixelBufferWidthKey: @(_vW),
        (id)kCVPixelBufferHeightKey: @(_vH),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    VTDecompressionOutputCallbackRecord cb = {
        .decompressionOutputCallback = SCDecodeOutputCallback,
        .decompressionOutputRefCon = (__bridge void *)self,
    };
    st = VTDecompressionSessionCreate(kCFAllocatorDefault, _vfmt, NULL,
                                      (__bridge CFDictionaryRef)attrs, &cb, &_vt);
    if (st != noErr || !_vt) {
        SC_LOG(@"[VT] session create failed %d", (int)st);
        return NO;
    }
    _waitingKeyframe = YES;
    SC_LOG(@"[VT] ready %lux%lu", (unsigned long)_vW, (unsigned long)_vH);
    return YES;
}

static void SCDecodeOutputCallback(void *refCon,
                                   void *sourceFrameRefCon,
                                   OSStatus status,
                                   VTDecodeInfoFlags infoFlags,
                                   CVImageBufferRef imageBuffer,
                                   CMTime pts,
                                   CMTime duration) {
    SCDecoder *self = (__bridge SCDecoder *)refCon;
    if (status != noErr || !imageBuffer) {
        [self noteOutputFailure:status flags:infoFlags];
        return;
    }
    if (self.onVideoFrame) self.onVideoFrame((CVPixelBufferRef)imageBuffer, pts);
}

- (void)noteOutputFailure:(OSStatus)status flags:(VTDecodeInfoFlags)flags {
    _consecutiveErrors++;
    if (_consecutiveErrors >= 8) {
        SC_LOG(@"[VT] too many errors (%d), rebuilding session", (int)status);
        _consecutiveErrors = 0;
        _waitingKeyframe = YES;
    }
    if (self.onError) self.onError([NSString stringWithFormat:@"VT decode failed %d flags=0x%x",
                                    (int)status, (unsigned)flags]);
}

- (void)feedVideoConfig:(NSData *)avcC {
    if (!avcC.length) return;
    NSData *sps = nil, *pps = nil;

    if (SCParseAVCC(avcC, &sps, &pps)) {
        /* 标准 avcC */
    } else {
        /* Annex-B 参数集 */
        for (NSData *nal in SCSplitAnnexB(avcC)) {
            if (!nal.length) continue;
            const uint8_t *nb = (const uint8_t *)nal.bytes;
            uint8_t t = nb[0] & 0x1F;
            if (t == 7) sps = nal;
            if (t == 8) pps = nal;
        }
        if (!sps || !pps) {
            SC_LOG(@"[VT] config parse failed (%lu bytes)", (unsigned long)avcC.length);
            return;
        }
    }

    if (!sps || !pps) {
        SC_LOG(@"[VT] missing SPS/PPS");
        return;
    }
    _sps = sps;
    _pps = pps;
    [self buildVideoSession];
}

#pragma mark - H.264 帧

- (void)feedVideoFrame:(NSData *)accessUnit ptsUS:(uint64_t)ptsUS {
    if (!accessUnit.length) return;
    dispatch_async(_q, ^{
        if (!self->_vt && ![self buildVideoSession]) return;
        if (ptsUS) self->_lastPtsUS = ptsUS;

        const uint8_t *p = accessUnit.bytes;
        NSUInteger i = 0;
        NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
        while (i + 4 <= accessUnit.length) {
            uint32_t len = SCReadBE32(p + i);
            if (len == 0 || i + 4 + len > accessUnit.length) break;
            BOOL key = ((p[i + 4] & 0x1F) == 5);
            [ranges addObject:[NSValue valueWithRange:NSMakeRange(i + 4, len)]];
            if (key) self->_waitingKeyframe = NO;
            i += 4 + len;
        }
        if (!ranges.count) return;
        if (self->_waitingKeyframe) return;   /* 首帧必须是 IDR */

        CMSampleBufferRef sb = SCCreateAccessUnitSampleBuffer(self->_vfmt, accessUnit, ranges, ptsUS);
        if (!sb) return;

        VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
        VTDecodeInfoFlags infoFlags = 0;
        OSStatus st = VTDecompressionSessionDecodeFrame(self->_vt, sb, flags, NULL, &infoFlags);
        CFRelease(sb);
        if (st != noErr) [self noteOutputFailure:st flags:infoFlags];
    });
}

/* 组 CMBlockBuffer + CMSampleBuffer
 *
 * 关键修复：整个 access unit 作为「一个」sample 交给 VideoToolbox。
 * 之前这里把 NAL 个数当 sampleCount，却给 sampleSizeArray 传了 NULL，
 * CMSampleBufferCreateReady 会按这个个数去读空指针 → 越界访问 →
 * 电脑端一连上、第一帧到达就闪退。
 * 正确写法：sampleCount=1、尺寸数组为 NULL（尺寸由 block buffer 推导）。
 * AVCC 的 4 字节长度前缀与 format description 里 nalUnitHeaderLength=4 对应。 */
static CMSampleBufferRef SCCreateAccessUnitSampleBuffer(CMVideoFormatDescriptionRef fmt,
                                                        NSData *au,
                                                        NSArray<NSValue *> *ranges,
                                                        uint64_t ptsUS) {
    (void)ranges;
    if (!fmt || !au.length) return NULL;

    size_t total = au.length;
    CMBlockBufferRef bb = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, total,
                                           kCFAllocatorDefault, NULL, 0, total, 0, &bb) != noErr || !bb) {
        return NULL;
    }
    if (CMBlockBufferReplaceDataBytes(au.bytes, bb, 0, total) != noErr) {
        CFRelease(bb);
        return NULL;
    }

    CMTime pts = CMTimeMake((int64_t)ptsUS, 1000000);
    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = pts,
        .decodeTimeStamp = kCMTimeInvalid,
    };
    CMSampleBufferRef sb = NULL;
    CVReturn r = CMSampleBufferCreateReady(kCFAllocatorDefault, bb, fmt,
                                           1, 1, &timing, 0, NULL, &sb);
    CFRelease(bb);
    return (r == kCVReturnSuccess) ? sb : NULL;
}

#pragma mark - AAC

- (BOOL)configureAudioDesc:(NSData *)asc {
    const uint8_t *p = asc.bytes;
    if (!asc.length || !p) return NO;

    /* AudioSpecificConfig: 5bit objectType / 4bit freqIdx / 4bit channelConfig / 3bit frameLen */
    UInt32 freqIdx = (asc.length > 1) ? (((p[0] & 0x07) << 1) | (p[1] >> 7)) : 4;
    UInt32 chans   = (asc.length > 1) ? ((p[1] >> 3) & 0x0F) : 2;

    static const UInt32 rates[] = { 96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                    22050, 16000, 12000, 11025, 8000, 7350 };
    UInt32 rate = (freqIdx < sizeof(rates) / sizeof(rates[0])) ? rates[freqIdx] : 44100;
    if (chans == 0 || chans > 2) chans = 2;

    if (_aconv) { AudioConverterDispose(_aconv); _aconv = NULL; }

    memset(&_inASBD, 0, sizeof(_inASBD));
    _inASBD.mSampleRate = rate;
    _inASBD.mFormatID = kAudioFormatMPEG4AAC;
    _inASBD.mChannelsPerFrame = chans;
    _inASBD.mFramesPerPacket = 1024;
    _inASBD.mBytesPerPacket = 0;
    _inASBD.mBytesPerFrame = 0;

    memset(&_outASBD, 0, sizeof(_outASBD));
    _outASBD.mSampleRate = rate;
    _outASBD.mFormatID = kAudioFormatLinearPCM;
    _outASBD.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    _outASBD.mChannelsPerFrame = chans;
    _outASBD.mFramesPerPacket = 1;
    _outASBD.mBitsPerChannel = 16;
    _outASBD.mBytesPerFrame = 2 * chans;
    _outASBD.mBytesPerPacket = 2 * chans;

    OSStatus st = AudioConverterNew(&_inASBD, &_outASBD, &_aconv);
    if (st != noErr) {
        SC_LOG(@"[AAC] converter create failed %d", (int)st);
        return NO;
    }
    SC_LOG(@"[AAC] ready %uHz ch=%u", (unsigned)rate, (unsigned)chans);
    return YES;
}

- (void)feedAudioConfig:(NSData *)asc {
    dispatch_async(_q, ^{
        [self configureAudioDesc:asc];
    });
}

- (void)feedAudioFrame:(NSData *)rawFrame ptsUS:(uint64_t)ptsUS {
    if (!rawFrame.length) return;
    dispatch_async(_q, ^{
        if (!self->_aconv) return;

        /* 给 AAC 前置 ADTS 头，AudioConverter 两种都吃，显式 ADTS 更稳 */
        const UInt32 samplesPerPacket = 1024;
        const UInt32 chans = self->_inASBD.mChannelsPerFrame;
        const UInt32 rate = (UInt32)self->_inASBD.mSampleRate;
        UInt32 rateIdx = 4;
        static const UInt32 rates[] = { 96000, 88200, 64000, 48000, 44100, 32000, 24000,
                                        22050, 16000, 12000, 11025, 8000, 7350 };
        for (UInt32 k = 0; k < sizeof(rates) / sizeof(rates[0]); k++) {
            if (rates[k] == rate) { rateIdx = k; break; }
        }

        NSUInteger flen = rawFrame.length + 7;
        NSMutableData *adts = [NSMutableData dataWithLength:flen];
        uint8_t *a = adts.mutableBytes;
        a[0] = 0xFF; a[1] = 0xF1;
        a[2] = (uint8_t)(((1 & 0x03) << 6) | ((rateIdx & 0x0F) << 2) | ((chans >> 2) & 0x01));
        a[3] = (uint8_t)(((chans & 0x03) << 6) | ((flen >> 11) & 0x03));
        a[4] = (uint8_t)((flen >> 3) & 0xFF);
        a[5] = (uint8_t)(((flen & 0x07) << 5) | 0x1F);
        a[6] = 0xFC;
        [rawFrame getBytes:a + 7 length:rawFrame.length];

        AudioStreamPacketDescription pd = {
            .mStartOffset = 0,
            .mVariableFramesInPacket = 0,
            .mDataByteSize = (UInt32)adts.length,
        };
        AudioBufferList *abl = (AudioBufferList *)malloc(sizeof(AudioBufferList));
        abl->mNumberBuffers = 1;
        abl->mBuffers[0].mNumberChannels = chans;
        abl->mBuffers[0].mDataByteSize = (UInt32)adts.length;
        abl->mBuffers[0].mData = a;

        NSUInteger outCap = samplesPerPacket * 2 * chans * 2;
        NSMutableData *out = [NSMutableData dataWithLength:outCap];
        AudioBufferList *outAbl = (AudioBufferList *)malloc(sizeof(AudioBufferList));
        outAbl->mNumberBuffers = 1;
        outAbl->mBuffers[0].mNumberChannels = chans;
        outAbl->mBuffers[0].mDataByteSize = (UInt32)outCap;
        outAbl->mBuffers[0].mData = out.mutableBytes;

        NSUInteger totalIn = adts.length;
        NSMutableData *pcm = [NSMutableData data];
        while (totalIn > 0) {
            UInt32 pkt = 1;
            outAbl->mBuffers[0].mDataByteSize = (UInt32)outCap;
            OSStatus st = AudioConverterFillComplexBuffer(
                self->_aconv, SCAACInputProc, abl, &pkt, outAbl, &pd);
            if (st == noErr && outAbl->mBuffers[0].mDataByteSize) {
                [pcm appendBytes:outAbl->mBuffers[0].mData
                          length:outAbl->mBuffers[0].mDataByteSize];
            }
            break;
        }

        free(outAbl);
        free(abl);

        if (pcm.length && self.onAudioFrame) {
            self.onAudioFrame(pcm, rate, chans, CMTimeMake((int64_t)ptsUS, 1000000));
        }
    });
}

static OSStatus SCAACInputProc(AudioConverterRef inAudioConverter,
                               UInt32 *ioNumberDataPackets,
                               AudioBufferList *ioData,
                               AudioStreamPacketDescription **outDataPacketDescription,
                               void *inUserData) {
    AudioBufferList *src = (AudioBufferList *)inUserData;
    if (!src || !ioData) {
        *ioNumberDataPackets = 0;
        return noErr;
    }
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0] = src->mBuffers[0];
    *ioNumberDataPackets = 1;
    if (outDataPacketDescription) *outDataPacketDescription = NULL;
    return noErr;
}

#pragma mark - 生命周期

- (void)flush {
    dispatch_sync(_q, ^{
        if (self->_vt) VTDecompressionSessionWaitForAsynchronousFrames(self->_vt);
    });
}

- (void)invalidate {
    if (_vt) { VTDecompressionSessionInvalidate(_vt); CFRelease(_vt); _vt = NULL; }
    if (_vfmt) { CFRelease(_vfmt); _vfmt = NULL; }
    if (_aconv) { AudioConverterDispose(_aconv); _aconv = NULL; }
}

@end
