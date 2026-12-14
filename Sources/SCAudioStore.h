#import "SCCommon.h"

/* 音频注入：把解码出来的 PCM 送进 AVAudioSession 的输入链路。
 * 做法：hook AVAudioInputNode 的 installTapOnBus，让 tap 的 buffer 被"填充"成外部 PCM。
 * 抖音用 AVAudioEngine 采集麦克风时会把 tap 装在自己的 inputNode 上。
 */

@interface SCAudioStore : NSObject

+ (instancetype)shared;

@property (atomic, assign, getter=isActive) BOOL active;      /* 外部音频是否在供数 */
@property (atomic, assign, getter=isMuted) BOOL muted;
@property (atomic, readonly) UInt32 inSampleRate;
@property (atomic, readonly) UInt32 inChannels;

- (void)pushPCM:(NSData *)pcm16 sampleRate:(UInt32)rate channels:(UInt32)channels pts:(CMTime)pts;

/* 供 hook 使用的填充函数：把外部 PCM 写进 AVAudioPCMBuffer */
- (BOOL)fillBuffer:(AVAudioPCMBuffer *)buffer requestTime:(AVAudioTime *)when;
- (void)stop;

@end