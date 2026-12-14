#import "SCCommon.h"
#import "SCLicense.h"
#import "SCConfig.h"
#import "SCPipeline.h"
#import "SCFrameStore.h"
#import "SCPanel.h"

/* 卡密激活窗口：启动时若本地无有效 license 就弹出，输入后校验。 */

@interface SCCardPrompt : NSObject

+ (instancetype)shared;
- (void)presentWithMessage:(NSString *)message;
- (void)dismiss;
- (BOOL)isShowing;

@end

@implementation SCCardPrompt {
    UIWindow *_window;
    UIViewController *_vc;
    UILabel *_messageLabel;
    UITextField *_field;
    UIButton *_activateBtn;
    UIWindow *_previousKeyWindow;
}

+ (instancetype)shared {
    static SCCardPrompt *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SCCardPrompt new]; });
    return inst;
}

- (BOOL)isShowing { return _window != nil; }

- (void)presentWithMessage:(NSString *)message {
    if (_window) { [self updateMessage:message]; return; }

    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                if (scene.activationState != UISceneActivationStateForegroundActive) continue;
                w = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
                break;
            }
        }
        if (!w) w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        self->_previousKeyWindow = [UIApplication sharedApplication].keyWindow;
        self->_window = w;
        w.windowLevel = UIWindowLevelAlert + 200;
        w.backgroundColor = [UIColor clearColor];
        w.rootViewController = [UIViewController new];
        w.rootViewController.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
        w.hidden = NO;

        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 300, 190)];
        card.center = w.rootViewController.view.center;
        card.backgroundColor = [UIColor systemBackgroundColor];
        card.layer.cornerRadius = 16;
        card.layer.masksToBounds = YES;
        [w.rootViewController.view addSubview:card];

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 20, 260, 24)];
        title.text = @"sy can 授权";
        title.font = [UIFont boldSystemFontOfSize:17];
        [card addSubview:title];

        self->_messageLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 50, 260, 20)];
        self->_messageLabel.font = [UIFont systemFontOfSize:12];
        self->_messageLabel.textColor = [UIColor secondaryLabelColor];
        [card addSubview:self->_messageLabel];

        self->_field = [[UITextField alloc] initWithFrame:CGRectMake(20, 78, 260, 40)];
        self->_field.placeholder = @"VCTG-XXXX-XXXX-XXXX-XXXX-XXXX";
        self->_field.borderStyle = UITextBorderStyleRoundedRect;
        self->_field.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
        self->_field.autocorrectionType = UITextAutocorrectionTypeNo;
        self->_field.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
        [card addSubview:self->_field];

        self->_activateBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        self->_activateBtn.frame = CGRectMake(20, 128, 260, 44);
        [self->_activateBtn setTitle:@"激活" forState:UIControlStateNormal];
        [self->_activateBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self->_activateBtn.backgroundColor = [UIColor systemBlueColor];
        self->_activateBtn.layer.cornerRadius = 10;
        self->_activateBtn.layer.masksToBounds = YES;
        [self->_activateBtn addTarget:self action:@selector(activateTapped) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:self->_activateBtn];

        [self updateMessage:message];
    });
}

- (void)updateMessage:(NSString *)message {
    _messageLabel.text = message.length ? message : @"请输入卡密；本地模式可直接跳过";
}

- (void)activateTapped {
    _activateBtn.enabled = NO;
    [_activateBtn setTitle:@"验证中…" forState:UIControlStateNormal];
    NSString *key = [_field.text stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    __weak typeof(self) weakSelf = self;
    [[SCLicense shared] activateWithCardKey:key completion:^(BOOL ok, NSString *msg) {
        typeof(self) self_ = weakSelf;
        if (!self_) return;
        self_->_activateBtn.enabled = YES;
        [self_->_activateBtn setTitle:@"激活" forState:UIControlStateNormal];
        if (ok) {
            [self_ dismiss];
            [[SCPipeline shared] reloadConfig];
        } else {
            [self_ updateMessage:msg ?: @"激活失败"];
        }
    }];
}

- (void)dismiss {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_window.hidden = YES;
        self->_window = nil;
        [self->_previousKeyWindow makeKeyWindow];
    });
}

@end
