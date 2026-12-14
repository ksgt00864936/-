#import "SCCommon.h"

@class SCDecoder;

/* 管线总控：选源 -> 拉流/收流 -> 解码 -> 写帧仓库/音频仓库 */
@interface SCPipeline : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL shouldInject;       /* 是否注入画面 */
@property (nonatomic, readonly) BOOL shouldInjectAudio;  /* 是否注入音频 */

- (void)start;
- (void)stop;
- (void)reloadConfig;

- (void)captureSessionDidStart;
- (void)captureSessionWillStop;

- (void)setTransportConnected:(BOOL)connected source:(NSString *)source;

/* 供 UI 用 */
- (NSString *)statusLine;
- (BOOL)isTransportConnected;
- (NSString *)transportName;
- (void)setLocalPath:(NSString *)path;

@end