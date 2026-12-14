#import "SCCommon.h"
#import "SCDecoder.h"

/* RTSP 拉流（TCP interleaved）：DESCRIBE -> SETUP(video/audio) -> PLAY
 * 适配 OBS 的 RTSP 输出（mediamtx / rtsp-simple-server 均可）
 */

@interface SCRTSPPuller : NSObject

@property (nonatomic, copy) SCFrameCallback onVideoFrame;
@property (nonatomic, copy) SCAudioCallback onAudioFrame;
@property (nonatomic, strong) SCDecoder *decoder;
@property (nonatomic, copy) void (^onStateChanged)(BOOL connected, NSString *reason);

@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) long long decodedFrames;

- (instancetype)initWithURL:(NSString *)url;
- (void)start;
- (void)stop;
- (void)requestKeyframe;

@end
