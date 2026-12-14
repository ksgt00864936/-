#import "SCCommon.h"
#import "SCDecoder.h"

/* VCU1 接收器：device 侧监听 28765，OBS PC 用 usbmuxd 转发进来。
 * 头：magic[4]="VCU1" ver[1]=1 type[1] flags[BE16] len[BE32] seq[BE32] pts[BE64]
 */

typedef void (^SCUSBStateCallback)(BOOL connected, NSString *reason);

@interface SCUSBPuller : NSObject

@property (nonatomic, assign) uint16_t listenPort;
@property (nonatomic, copy) SCFrameCallback onVideoFrame;   /* 解出的 CVPixelBuffer */
@property (nonatomic, copy) SCAudioCallback onAudioFrame;
@property (nonatomic, strong) SCDecoder *decoder;
@property (nonatomic, copy) SCUSBStateCallback onStateChanged;
@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly, getter=isConnected) BOOL connected;
@property (nonatomic, copy, readonly) NSString *lastError;

- (instancetype)initWithPort:(uint16_t)port;
- (void)start;
- (void)stop;
- (void)sendKeepalive;
- (void)requestKeyframe;

@end
