#import "SCCommon.h"

@interface SCConfig : NSObject <NSCopying>

@property (nonatomic, assign) BOOL enabled;          /* 总开关：是否注入 */
@property (nonatomic, assign) NSInteger transport;   /* SCTransport */
@property (nonatomic, copy)   NSString *host;        /* RTSP 主机 */
@property (nonatomic, assign) uint16_t port;         /* RTSP 端口 / USB 端口(仅记录) */
@property (nonatomic, copy)   NSString *path;        /* RTSP 路径，默认 /live/obs */
@property (nonatomic, copy)   NSString *localPath;   /* 本地文件路径 */
@property (nonatomic, assign) NSInteger rotation;    /* 0/90/180/270 */
@property (nonatomic, assign) BOOL mirrored;         /* 水平镜像 */
@property (nonatomic, assign) BOOL muted;            /* 静音（不注入音频） */
@property (nonatomic, copy)   NSString *cardKey;     /* 卡密 */
@property (nonatomic, copy)   NSString *license;     /* 服务端下发的 compact license */
@property (nonatomic, assign) double offlineUntil;   /* 离线宽限截止（unix） */

+ (instancetype)shared;
+ (NSString *)preferencesPath;
- (void)reload;
- (void)save;
- (NSString *)transportName;
- (NSString *)pullURL;
- (BOOL)hasConfiguredSource;

@end
