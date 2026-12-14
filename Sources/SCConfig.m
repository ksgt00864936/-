#import "SCConfig.h"

@implementation SCConfig

+ (instancetype)shared {
    static SCConfig *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [SCConfig new];
        [inst reload];
    });
    return inst;
}

+ (NSString *)preferencesPath {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        /* 自签环境里 /var/mobile/Library/Preferences 是写不进去的（沙盒拒绝），
         * 原来写那里会导致"点了直连，重启又变回已关闭"。改存 App 自己的容器。 */
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                                       NSUserDomainMask, YES);
        NSString *dir = dirs.firstObject;
        if (!dir.length) dir = NSTemporaryDirectory();
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        path = [dir stringByAppendingPathComponent:@"com.sycan.clone.plist"];
    });
    return path;
}

- (id)init {
    if ((self = [super init])) {
        _enabled = NO;
        _transport = SCTransportUSB;
        _host = @"127.0.0.1";
        _port = SC_DEFAULT_PORT;
        _path = @"/live/obs";
        _localPath = @"";
        _rotation = 0;
        _mirrored = NO;
        _muted = NO;
        _cardKey = @"";
        _license = @"";
        _offlineUntil = 0;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    SCConfig *c = [[SCConfig allocWithZone:zone] init];
    c.enabled = self.enabled;
    c.transport = self.transport;
    c.host = self.host;
    c.port = self.port;
    c.path = self.path;
    c.localPath = self.localPath;
    c.rotation = self.rotation;
    c.mirrored = self.mirrored;
    c.muted = self.muted;
    c.cardKey = self.cardKey;
    c.license = self.license;
    c.offlineUntil = self.offlineUntil;
    return c;
}

- (void)reload {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[SCConfig preferencesPath]];
    if (![d isKindOfClass:[NSDictionary class]]) {
        /* 兼容旧版写在 /var/mobile/Library/Preferences 的配置 */
        d = [NSDictionary dictionaryWithContentsOfFile:SC_PREFS_PATH];
    }
    if (![d isKindOfClass:[NSDictionary class]]) {
        SC_LOG(@"prefs not found at %@, using defaults", [SCConfig preferencesPath]);
        return;
    }
    self.enabled    = [d[@"enabled"] boolValue];
    self.transport  = [d[@"transport"] integerValue];
    self.host       = d[@"host"] ?: self.host;
    self.port       = (uint16_t)([d[@"port"] unsignedIntValue] ?: SC_DEFAULT_PORT);
    self.path       = d[@"path"] ?: self.path;
    self.localPath  = d[@"localPath"] ?: @"";
    self.rotation   = [d[@"rotation"] integerValue];
    self.mirrored   = [d[@"mirrored"] boolValue];
    self.muted      = [d[@"muted"] boolValue];
    self.cardKey    = d[@"card_key"] ?: @"";
    self.license    = d[@"license"] ?: @"";
    self.offlineUntil = [d[@"offline_until"] doubleValue];

    /* 归一化旋转角 */
    NSInteger r = ((self.rotation % 360) + 360) % 360;
    if (r % 90) r = 0;
    self.rotation = r;

    SC_LOG(@"config loaded enabled=%d transport=%@ host=%@:%u path=%@ rot=%ld mirror=%d muted=%d",
           self.enabled, [self transportName], self.host, self.port, self.path,
           (long)self.rotation, self.mirrored, self.muted);
}

- (void)save {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSDictionary *old = [NSDictionary dictionaryWithContentsOfFile:[SCConfig preferencesPath]];
    if ([old isKindOfClass:[NSDictionary class]]) [d addEntriesFromDictionary:old];

    d[@"enabled"]   = @(self.enabled);
    d[@"transport"] = @(self.transport);
    d[@"host"]      = self.host ?: @"127.0.0.1";
    d[@"port"]      = @(self.port);
    d[@"path"]      = self.path ?: @"/live/obs";
    d[@"localPath"] = self.localPath ?: @"";
    d[@"rotation"]  = @(self.rotation);
    d[@"mirrored"]  = @(self.mirrored);
    d[@"muted"]     = @(self.muted);
    d[@"card_key"]  = self.cardKey ?: @"";
    d[@"license"]   = self.license ?: @"";
    d[@"offline_until"] = @(self.offlineUntil);

    NSString *path = [SCConfig preferencesPath];
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    [d writeToFile:path atomically:YES];
    SC_LOG(@"config saved to %@", path);
}

- (NSString *)transportName {
    switch (self.transport) {
        case SCTransportUSB:   return @"直连";
        case SCTransportRTSP:  return @"拉流";
        case SCTransportFile:  return @"内录";
        case SCTransportAlbum: return @"相册";
    }
    return @"未知";
}

- (NSString *)pullURL {
    if (self.transport == SCTransportFile || self.transport == SCTransportAlbum) {
        return self.localPath.length ? self.localPath : nil;
    }
    if (self.transport == SCTransportRTSP) {
        NSString *p = self.path.length ? self.path : @"/live/obs";
        if (![p hasPrefix:@"/"]) p = [@"/" stringByAppendingString:p];
        return [NSString stringWithFormat:@"rtsp://%@:%u%@", self.host, self.port, p];
    }
    return nil;
}

- (BOOL)hasConfiguredSource {
    if (self.transport == SCTransportFile || self.transport == SCTransportAlbum) {
        return self.localPath.length > 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:self.localPath];
    }
    if (self.transport == SCTransportRTSP) return self.host.length > 0;
    return YES; /* USB 由设备侧监听决定 */
}

@end
