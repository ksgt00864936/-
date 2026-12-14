#import "SCCommon.h"

/* H.264 / AAC 解码器：AVCC(AVCC 长度前缀) + Annex-B 自动识别，VideoToolbox 硬解 */

typedef void (^SCFrameCallback)(CVPixelBufferRef pixelBuffer, CMTime pts);
typedef void (^SCAudioCallback)(NSData *pcm16, UInt32 sampleRate, UInt32 channels, CMTime pts);
typedef void (^SCErrorCallback)(NSString *reason);

@interface SCDecoder : NSObject

@property (nonatomic, copy) SCFrameCallback onVideoFrame;
@property (nonatomic, copy) SCAudioCallback onAudioFrame;
@property (nonatomic, copy) SCErrorCallback onError;

@property (nonatomic, readonly) BOOL videoReady;
@property (nonatomic, readonly) BOOL audioReady;
@property (nonatomic, readonly) NSUInteger videoWidth;
@property (nonatomic, readonly) NSUInteger videoHeight;

- (void)feedVideoConfig:(NSData *)avcC;      /* avcC 盒子内容或 Annex-B 参数集 */
- (void)feedVideoFrame:(NSData *)accessUnit ptsUS:(uint64_t)ptsUS;
- (void)feedAudioConfig:(NSData *)asc;       /* AAC AudioSpecificConfig */
- (void)feedAudioFrame:(NSData *)rawFrame ptsUS:(uint64_t)ptsUS;

- (void)flush;
- (void)invalidate;

@end
