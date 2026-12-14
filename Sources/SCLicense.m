#import "SCLicense.h"
#import "SCConfig.h"
#import <CommonCrypto/CommonCrypto.h>
#import <sys/sysctl.h>

/* ======= 部署时替换成你自己的服务端公钥（P-256，base64，不要带 PEM 头） ======= */
static NSString *const kSCLicensePublicKeyB64 =
    @"MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE"
     "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

static NSString *const kSCLicenseBaseURL = @"https://your-domain.example";

@implementation SCLicense {
    NSURLSession *_session;
    BOOL _authorized;
    BOOL _requestInFlight;
    NSString *_status;
    NSString *_deviceId;
}

+ (instancetype)shared {
    static SCLicense *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SCLicense new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 12;
        cfg.timeoutIntervalForResource = 20;
        _session = [NSURLSession sessionWithConfiguration:cfg];
        _status = @"未激活";
    }
    return self;
}

- (BOOL)isAuthorized { return _authorized; }
- (NSString *)statusText { return _status ?: @""; }

#pragma mark - 设备标识

- (NSString *)deviceId {
    if (_deviceId) return _deviceId;
    NSString *key = @"com.sycan.clone.device-id";
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:key];
    if (!v.length) {
        /* IDFV 可能为 nil（未登录），拼一个稳定指纹 */
        NSString *idfv = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"";
        NSString *hw = @"iphone";
        size_t len = 0;
        sysctlbyname("hw.machine", NULL, &len, NULL, 0);
        if (len) {
            char *buf = malloc(len);
            if (sysctlbyname("hw.machine", buf, &len, NULL, 0) == 0) {
                hw = [NSString stringWithUTF8String:buf] ?: @"iphone";
            }
            free(buf);
        }
        NSString *seed = [NSString stringWithFormat:@"%@|%@", idfv, hw];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(seed.UTF8String, (CC_LONG)seed.length, digest);
        NSMutableString *hex = [NSMutableString string];
        for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
        v = hex;
        [[NSUserDefaults standardUserDefaults] setObject:v forKey:key];
    }
    _deviceId = v;
    return v;
}

#pragma mark - 启动校验

- (void)startWithCompletion:(void (^)(BOOL))completion {
    SCConfig *c = [SCConfig shared];
    if (c.license.length && c.offlineUntil > [NSDate date].timeIntervalSince1970) {
        _authorized = YES;
        _status = @"离线授权有效";
        if (completion) completion(YES);
        [self refreshInBackground];
        return;
    }
    if (c.license.length) {
        BOOL ok = [self verifyCompactLicense:c.license];
        _authorized = ok;
        _status = ok ? @"授权有效" : @"授权已过期";
        if (completion) completion(ok);
        if (ok) return;
    }
    _authorized = NO;
    _status = @"未激活";
    if (completion) completion(NO);
}

#pragma mark - 激活

- (void)activateWithCardKey:(NSString *)cardKey completion:(void (^)(BOOL, NSString *))completion {
    if (_requestInFlight) return;
    _requestInFlight = YES;

    NSDictionary *body = @{
        @"card_key": cardKey ?: @"",
        @"device_id": [self deviceId],
        @"model": [[UIDevice currentDevice] model] ?: @"iPhone",
        @"system": [[UIDevice currentDevice] systemVersion] ?: @"",
        @"client_version": @(SC_VERSION),
    };
    NSMutableURLRequest *req = [self requestWithPath:@"/api/v1/activate" body:body];
    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        self_->_requestInFlight = NO;
        if (err) {
            self_->_status = [NSString stringWithFormat:@"网络错误 %@", err.localizedDescription];
            if (completion) completion(NO, self_->_status);
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data ?: [NSData data] options:0 error:NULL];
        NSInteger code = [json[@"code"] integerValue];
        NSDictionary *d = [json[@"data"] isKindOfClass:[NSDictionary class]] ? json[@"data"] : nil;
        NSString *lic = d[@"license"];
        if (code != 0 || !lic.length) {
            self_->_status = json[@"message"] ?: @"激活失败";
            if (completion) completion(NO, self_->_status);
            return;
        }
        SCConfig *c = [SCConfig shared];
        c.cardKey = cardKey;
        c.license = lic;
        c.offlineUntil = [d[@"offline_until"] doubleValue];
        [c save];

        BOOL ok = [self_ verifyCompactLicense:lic];
        self_->_authorized = ok;
        self_->_status = ok ? @"授权有效" : @"签名校验失败";
        if (completion) completion(ok, self_->_status);
    }];
    [task resume];
}

- (void)refreshInBackground {
    SCConfig *c = [SCConfig shared];
    if (!c.cardKey.length) return;
    NSDictionary *body = @{ @"card_key": c.cardKey, @"device_id": [self deviceId] };
    NSMutableURLRequest *req = [self requestWithPath:@"/api/v1/verify" body:body];
    __weak typeof(self) weakSelf = self;
    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) return;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data ?: [NSData data] options:0 error:NULL];
        NSDictionary *d = json[@"data"];
        if (![d isKindOfClass:[NSDictionary class]]) return;
        NSString *lic = d[@"license"];
        if (!lic.length) return;
        SCConfig *c2 = [SCConfig shared];
        c2.license = lic;
        c2.offlineUntil = [d[@"offline_until"] doubleValue];
        [c2 save];
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_authorized = [strongSelf verifyCompactLicense:lic];
        strongSelf->_status = strongSelf->_authorized ? @"授权有效" : @"签名校验失败";
    }] resume];
}

#pragma mark - 本地验签

- (NSMutableURLRequest *)requestWithPath:(NSString *)path body:(NSDictionary *)body {
    NSURL *url = [NSURL URLWithString:[kSCLicenseBaseURL stringByAppendingString:path]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"SyCan/%@ iOS", @(SC_VERSION)] forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    return req;
}

/* compact = "VCTG1." + base64url(payload) + "." + base64url(ES256(payload)) */
- (BOOL)verifyCompactLicense:(NSString *)compact {
    NSArray *parts = [compact componentsSeparatedByString:@"."];
    if (parts.count != 3 || ![parts[0] isEqualToString:@"VCTG1"]) return NO;

    NSData *payload = SCBase64URLDecode(parts[1]);
    NSData *sig = SCBase64URLDecode(parts[2]);
    if (!payload.length || sig.length != 64) return NO;

    SecKeyRef key = SCPublicKeyFromBase64(kSCLicensePublicKeyB64);
    if (!key) { SC_LOG(@"[LIC] bad embedded public key"); return NO; }

    CFErrorRef err = NULL;
    BOOL ok = SecKeyVerifySignature(key,
                                    kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                    (__bridge CFDataRef)payload,
                                    (__bridge CFDataRef)sig,
                                    &err);
    CFRelease(key);

    if (!ok) {
        SC_LOG(@"[LIC] signature invalid %@", err ? CFBridgingRelease(err) : @"");
        return NO;
    }

    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
    double exp = [p[@"expires_at"] doubleValue];
    double now = [NSDate date].timeIntervalSince1970;
    if (exp > 0 && now > exp) {
        SC_LOG(@"[LIC] expired at %.0f now=%.0f", exp, now);
        return NO;
    }
    SC_LOG(@"[LIC] ok expires=%.0f product=%@", exp, p[@"product"]);
    return YES;
}

static NSData *SCBase64URLDecode(NSString *s) {
    NSMutableString *t = [s mutableCopy];
    [t replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, t.length)];
    [t replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, t.length)];
    while (t.length % 4) [t appendString:@"="];
    return [[NSData alloc] initWithBase64EncodedString:t options:0];
}

static SecKeyRef SCPublicKeyFromBase64(NSString *b64) {
    NSData *der = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!der.length) return NULL;
    NSDictionary *attrs = @{
        (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom,
        (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic,
        (id)kSecAttrKeySizeInBits: @256,
    };
    CFErrorRef err = NULL;
    SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)der,
                                         (__bridge CFDictionaryRef)attrs, &err);
    if (!key && err) {
        SC_LOG(@"[LIC] SecKeyCreateWithData failed %@", CFBridgingRelease(err));
    }
    return key;
}

@end