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
- (NSString *)statusLine;      /* 状态词：待机/直连/Wi-Fi 轻量/视频播放中/连接异常 */
- (NSString *)detailLine;      /* 详细原因：等待直连画面/等待首帧/具体错误 */
- (BOOL)isTransportConnected;
- (NSString *)transportName;
- (void)setLocalPath:(NSString *)path;

@end