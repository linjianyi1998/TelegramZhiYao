// ZYUI.m
// 桌面悬浮球「知遥」+ 可视化控制面板（功能 / 自检 / 更新 / 关于）
// 全部使用公开 UIKit API，纯代码布局（Auto Layout），不依赖任何第三方库。

#import "ZYUI.h"
#import "ZYCommon.h"
#import "ZYLog.h"
#import "ZYPremium.h"
#import <QuartzCore/QuartzCore.h>

#pragma mark - Theme

static UIColor *ZYAccentColor(void) {
    return [UIColor colorWithRed:0.45 green:0.36 blue:0.95 alpha:1.0];
}

static UIColor *ZYTextPrimaryColor(void) {
    return [UIColor colorWithWhite:0.97 alpha:1.0];
}

static UIColor *ZYTextSecondaryColor(void) {
    return [UIColor colorWithWhite:0.68 alpha:1.0];
}

#pragma mark - Overlay window

@interface ZYOverlayWindow : UIWindow
@end

@implementation ZYOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    // 空白区域不拦截触摸，让事件穿透到底下的 Telegram 界面
    if (hit == self.rootViewController.view) {
        return nil;
    }
    return hit;
}

@end

#pragma mark - Panel view controller

@interface ZYPanelViewController : UIViewController
@property (nonatomic, copy) void (^onClose)(void);
@property (nonatomic, strong) UISegmentedControl *segment;
@property (nonatomic, strong) UIView *contentContainer;
@property (nonatomic, strong) UIView *featureView;
@property (nonatomic, strong) UIView *diagView;
@property (nonatomic, strong) UIView *changelogView;
@property (nonatomic, strong) UIView *aboutView;
@property (nonatomic, strong) UITextView *diagTextView;
@property (nonatomic, strong) UITextView *changelogTextView;
@end

#pragma mark - Overlay root view controller

@interface ZYOverlayRootViewController : UIViewController
@property (nonatomic, strong) UIButton *floatingButton;
@property (nonatomic, assign) BOOL panelShowing;
@end

@implementation ZYOverlayRootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = CGRectMake(12.0, 180.0, 54.0, 54.0);
    [button setTitle:@"知遥" forState:UIControlStateNormal];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightBold];
    button.backgroundColor = ZYAccentColor();
    button.layer.cornerRadius = 27.0;
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    button.layer.shadowColor = [UIColor blackColor].CGColor;
    button.layer.shadowOpacity = 0.38;
    button.layer.shadowRadius = 8.0;
    button.layer.shadowOffset = CGSizeMake(0.0, 3.0);
    button.clipsToBounds = NO;
    [button addTarget:self action:@selector(openPanel) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [button addGestureRecognizer:pan];

    [self.view addSubview:button];
    self.floatingButton = button;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    static BOOL positioned = NO;
    CGSize size = self.view.bounds.size;
    if (!positioned && size.width > 1.0 && size.height > 1.0) {
        positioned = YES;
        self.floatingButton.center = CGPointMake(size.width - 12.0 - 27.0, size.height * 0.55);
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    UIView *button = gesture.view;
    if (button == nil) {
        return;
    }
    CGSize size = self.view.bounds.size;
    if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint translation = [gesture translationInView:self.view];
        CGPoint center = CGPointMake(button.center.x + translation.x, button.center.y + translation.y);
        center.x = MAX(27.0 + 6.0, MIN(center.x, size.width - 27.0 - 6.0));
        center.y = MAX(27.0 + 60.0, MIN(center.y, size.height - 27.0 - 40.0));
        button.center = center;
        [gesture setTranslation:CGPointMake(0.0, 0.0) inView:self.view];
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        CGFloat margin = 12.0;
        CGFloat targetX = (button.center.x < size.width / 2.0) ? (margin + 27.0) : (size.width - margin - 27.0);
        CGFloat targetY = MAX(27.0 + 60.0, MIN(button.center.y, size.height - 27.0 - 40.0));
        [UIView animateWithDuration:0.25
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
                             button.center = CGPointMake(targetX, targetY);
                         }
                         completion:nil];
    }
}

- (void)openPanel {
    if (self.panelShowing || self.presentedViewController != nil) {
        return;
    }
    self.panelShowing = YES;
    ZYPanelViewController *panel = [[ZYPanelViewController alloc] init];
    panel.modalPresentationStyle = UIModalPresentationOverFullScreen;
    panel.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    __weak typeof(self) weakSelf = self;
    panel.onClose = ^{
        weakSelf.panelShowing = NO;
    };
    [self presentViewController:panel animated:YES completion:nil];
}

@end

#pragma mark - Panel implementation

@implementation ZYPanelViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.58];

    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.cornerRadius = 24.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.layer.borderWidth = 0.8;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    [self.view addSubview:card];

    UIView *header = [[UIView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = @"知遥";
    titleLabel.textColor = ZYTextPrimaryColor();
    titleLabel.font = [UIFont systemFontOfSize:21.0 weight:UIFontWeightBold];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:titleLabel];

    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.text = [NSString stringWithFormat:@"Telegram 增强插件 · v%@ · 作者 知遥", ZY_VERSION];
    subtitleLabel.textColor = ZYTextSecondaryColor();
    subtitleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:subtitleLabel];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [closeButton setTitle:@"✕" forState:UIControlStateNormal];
    [closeButton setTitleColor:ZYTextSecondaryColor() forState:UIControlStateNormal];
    closeButton.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    closeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    closeButton.layer.cornerRadius = 15.0;
    [closeButton addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:closeButton];

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.topAnchor constraintEqualToAnchor:header.topAnchor constant:2.0],
        [titleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:closeButton.leadingAnchor constant:-8.0],
        [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2.0],
        [subtitleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [subtitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:closeButton.leadingAnchor constant:-8.0],
        [closeButton.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [closeButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [closeButton.widthAnchor constraintEqualToConstant:30.0],
        [closeButton.heightAnchor constraintEqualToConstant:30.0],
    ]];

    self.segment = [[UISegmentedControl alloc] initWithItems:@[@"功能", @"自检", @"更新", @"关于"]];
    self.segment.translatesAutoresizingMaskIntoConstraints = NO;
    self.segment.selectedSegmentIndex = 0;
    self.segment.selectedSegmentTintColor = ZYAccentColor();
    self.segment.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    [self.segment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: ZYTextPrimaryColor(),
        NSFontAttributeName: [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold],
    } forState:UIControlStateNormal];
    [self.segment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSFontAttributeName: [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold],
    } forState:UIControlStateSelected];
    [self.segment addTarget:self action:@selector(segmentChanged:) forControlEvents:UIControlEventValueChanged];

    self.contentContainer = [[UIView alloc] init];
    self.contentContainer.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *contentView = card.contentView;
    [contentView addSubview:header];
    [contentView addSubview:self.segment];
    [contentView addSubview:self.contentContainer];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14.0],
        [card.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14.0],
        [card.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16.0],
        [card.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16.0],

        [header.topAnchor constraintEqualToAnchor:contentView.topAnchor constant:14.0],
        [header.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:16.0],
        [header.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-16.0],
        [header.heightAnchor constraintEqualToConstant:48.0],

        [self.segment.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12.0],
        [self.segment.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:14.0],
        [self.segment.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-14.0],
        [self.segment.heightAnchor constraintEqualToConstant:34.0],

        [self.contentContainer.topAnchor constraintEqualToAnchor:self.segment.bottomAnchor constant:12.0],
        [self.contentContainer.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:12.0],
        [self.contentContainer.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-12.0],
        [self.contentContainer.bottomAnchor constraintEqualToAnchor:contentView.bottomAnchor constant:-12.0],
    ]];

    self.featureView = [self buildFeatureView];
    self.diagView = [self buildDiagView];
    self.changelogView = [self buildChangelogView];
    self.aboutView = [self buildAboutView];

    NSArray<UIView *> *pages = @[self.featureView, self.diagView, self.changelogView, self.aboutView];
    for (NSUInteger i = 0; i < pages.count; i++) {
        UIView *page = pages[i];
        page.tag = (NSInteger)i;
        page.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentContainer addSubview:page];
        [NSLayoutConstraint activateConstraints:@[
            [page.topAnchor constraintEqualToAnchor:self.contentContainer.topAnchor],
            [page.leadingAnchor constraintEqualToAnchor:self.contentContainer.leadingAnchor],
            [page.trailingAnchor constraintEqualToAnchor:self.contentContainer.trailingAnchor],
            [page.bottomAnchor constraintEqualToAnchor:self.contentContainer.bottomAnchor],
        ]];
    }
    [self showTab:0];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshDiagnostics];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)closeTapped {
    __weak typeof(self) weakSelf = self;
    [self dismissViewControllerAnimated:YES completion:^{
        if (weakSelf.onClose) {
            weakSelf.onClose();
        }
    }];
}

- (void)segmentChanged:(UISegmentedControl *)segment {
    [self showTab:segment.selectedSegmentIndex];
}

- (void)showTab:(NSInteger)index {
    NSArray<UIView *> *pages = @[self.featureView, self.diagView, self.changelogView, self.aboutView];
    for (UIView *page in pages) {
        page.hidden = (page.tag != index);
    }
    if (index == 1) {
        [self refreshDiagnostics];
    }
}

#pragma mark Feature page

- (UILabel *)sectionLabelWithText:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.textColor = ZYTextSecondaryColor();
    label.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    return label;
}

- (UILabel *)noteLabelWithText:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.textColor = ZYTextSecondaryColor();
    label.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    label.numberOfLines = 0;
    return label;
}

- (UIView *)rowWithTitle:(NSString *)title subtitle:(NSString *)subtitle key:(ZYConfigKey)key {
    UIView *row = [[UIView alloc] init];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = title;
    titleLabel.textColor = ZYTextPrimaryColor();
    titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    titleLabel.numberOfLines = 1;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.text = subtitle;
    subtitleLabel.textColor = ZYTextSecondaryColor();
    subtitleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    subtitleLabel.numberOfLines = 0;
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.translatesAutoresizingMaskIntoConstraints = NO;
    toggle.onTintColor = ZYAccentColor();
    toggle.tag = key;
    toggle.on = ZYConfigBool(key);
    [toggle addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    [toggle setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    [row addSubview:titleLabel];
    [row addSubview:subtitleLabel];
    [row addSubview:toggle];

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:11.0],
        [titleLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:14.0],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:toggle.leadingAnchor constant:-10.0],

        [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:3.0],
        [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [subtitleLabel.trailingAnchor constraintEqualToAnchor:toggle.leadingAnchor constant:-10.0],
        [subtitleLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-11.0],

        [toggle.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [toggle.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12.0],
    ]];
    return row;
}

- (UIView *)groupViewWithRows:(NSArray<UIView *> *)rows {
    UIView *group = [[UIView alloc] init];
    group.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    group.layer.cornerRadius = 14.0;
    group.layer.cornerCurve = kCACornerCurveContinuous;
    group.layer.borderWidth = 0.5;
    group.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
    group.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:rows];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [group addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:group.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:group.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:group.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:group.bottomAnchor],
    ]];

    for (NSUInteger i = 1; i < rows.count; i++) {
        UIView *separator = [[UIView alloc] init];
        separator.translatesAutoresizingMaskIntoConstraints = NO;
        separator.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        [group addSubview:separator];
        [NSLayoutConstraint activateConstraints:@[
            [separator.heightAnchor constraintEqualToConstant:0.5],
            [separator.leadingAnchor constraintEqualToAnchor:group.leadingAnchor constant:14.0],
            [separator.trailingAnchor constraintEqualToAnchor:group.trailingAnchor],
            [separator.topAnchor constraintEqualToAnchor:rows[i].topAnchor],
        ]];
    }
    return group;
}

- (UIView *)buildFeatureView {
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.alwaysBounceVertical = YES;
    scroll.showsVerticalScrollIndicator = YES;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:4.0],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-10.0],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    [stack addArrangedSubview:[self sectionLabelWithText:@"会员与置顶"]];

    UIView *group = [self groupViewWithRows:@[
        [self rowWithTitle:@"总开关"
                  subtitle:@"关闭后所有功能立即失效（不卸载 Hook，仅放行原逻辑）"
                      key:ZYKeyEnabled],
        [self rowWithTitle:@"解锁 Telegram 会员"
                  subtitle:@"本地伪装会员身份：解锁会员界面、主题、徽章、贴纸入口与会员档位限制"
                      key:ZYKeyPremiumUnlock],
        [self rowWithTitle:@"无限置顶"
                  subtitle:@"解除客户端置顶数量校验，并拦截会员付费墙；实际置顶数量仍受服务器限制（免费 5 / 会员 10）"
                      key:ZYKeyUnlimitedPin],
        [self rowWithTitle:@"拦截会员付费墙"
                  subtitle:@"自动拦截 Premium 弹窗、会员宣传页与购买页"
                      key:ZYKeyBlockPaywall],
        [self rowWithTitle:@"详细日志"
                  subtitle:@"输出更多调试信息，排查问题时开启（自检页可查看日志）"
                      key:ZYKeyVerboseLog],
    ]];
    [stack addArrangedSubview:group];

    [stack addArrangedSubview:[self sectionLabelWithText:@"说明"]];
    UILabel *note = [self noteLabelWithText:
                     @"• 置顶上限由 Telegram 服务器强制校验：免费账号 5 个，会员账号 10 个，纯客户端插件无法突破服务器限制。\n"
                     @"• 想置顶更多聊天：把它们放进「聊天文件夹 / 归档」里置顶，官方允许每个文件夹置顶 100 个，不占主列表 5 个名额。\n"
                     @"• 开关即时生效，无需重启 App；面板可随时通过悬浮球再次打开。"];
    [stack addArrangedSubview:note];

    self.featureView = scroll;
    return scroll;
}

- (void)switchChanged:(UISwitch *)toggle {
    ZYConfigKey key = (ZYConfigKey)toggle.tag;
    ZYConfigSetBool(key, toggle.isOn);
    ZYLog(@"[ui] 开关 %@ = %@", ZYConfigKeyName(key), toggle.isOn ? @"开" : @"关");
    if (key == ZYKeyPremiumUnlock || key == ZYKeyUnlimitedPin || key == ZYKeyBlockPaywall) {
        [self refreshDiagnostics];
    }
}

#pragma mark Diagnostics page

- (UIButton *)accentButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    button.backgroundColor = ZYAccentColor();
    button.layer.cornerRadius = 10.0;
    button.layer.cornerCurve = kCACornerCurveContinuous;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintEqualToConstant:40.0].active = YES;
    return button;
}

- (UIView *)buildDiagView {
    UIView *container = [[UIView alloc] init];

    UITextView *textView = [[UITextView alloc] init];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.alwaysBounceVertical = YES;
    textView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    textView.textColor = ZYTextPrimaryColor();
    textView.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    textView.layer.cornerRadius = 12.0;
    textView.layer.cornerCurve = kCACornerCurveContinuous;
    textView.clipsToBounds = YES;
    textView.textContainerInset = UIEdgeInsetsMake(10.0, 8.0, 10.0, 8.0);
    textView.text = @"正在检测…";
    self.diagTextView = textView;

    UIButton *checkButton = [self accentButtonWithTitle:@"重新检测" action:@selector(refreshDiagnostics)];
    UIButton *copyButton = [self accentButtonWithTitle:@"复制自检信息" action:@selector(copyDiagnostics)];

    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[checkButton, copyButton]];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.spacing = 10.0;
    buttons.distribution = UIStackViewDistributionFillEqually;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;

    [container addSubview:textView];
    [container addSubview:buttons];

    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:container.topAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:buttons.topAnchor constant:-8.0],

        [buttons.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [buttons.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [buttons.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-2.0],
        [buttons.heightAnchor constraintEqualToConstant:40.0],
    ]];

    self.diagView = container;
    return container;
}

- (void)refreshDiagnostics {
    if (self.diagTextView == nil) {
        return;
    }
    self.diagTextView.text = ZYBuildDiagnostics();
}

- (void)copyDiagnostics {
    NSString *text = self.diagTextView.text.length > 0 ? self.diagTextView.text : ZYBuildDiagnostics();
    [UIPasteboard generalPasteboard].string = text;
    ZYLog(@"[ui] 自检信息已复制到剪贴板");
}

#pragma mark Changelog page

- (UIView *)buildChangelogView {
    UITextView *textView = [[UITextView alloc] init];
    textView.editable = NO;
    textView.selectable = YES;
    textView.alwaysBounceVertical = YES;
    textView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    textView.textColor = ZYTextPrimaryColor();
    textView.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    textView.layer.cornerRadius = 12.0;
    textView.layer.cornerCurve = kCACornerCurveContinuous;
    textView.clipsToBounds = YES;
    textView.textContainerInset = UIEdgeInsetsMake(12.0, 10.0, 12.0, 10.0);
    textView.text = ZYChangelogText();
    self.changelogTextView = textView;
    self.changelogView = textView;
    return textView;
}

#pragma mark About page

- (UIView *)infoRowWithTitle:(NSString *)title value:(NSString *)value {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = title;
    titleLabel.textColor = ZYTextSecondaryColor();
    titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [titleLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [titleLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.text = value;
    valueLabel.textColor = ZYTextPrimaryColor();
    valueLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    valueLabel.numberOfLines = 0;
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;

    [row addSubview:titleLabel];
    [row addSubview:valueLabel];
    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:9.0],
        [titleLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:14.0],
        [titleLabel.widthAnchor constraintEqualToConstant:56.0],
        [valueLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:9.0],
        [valueLabel.leadingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor constant:6.0],
        [valueLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14.0],
        [valueLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-9.0],
        [titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-9.0],
    ]];
    return row;
}

- (UIView *)buildAboutView {
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.alwaysBounceVertical = YES;
    scroll.showsVerticalScrollIndicator = YES;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 12.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:10.0],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-12.0],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    // 头像 + 名字
    UIStackView *profile = [[UIStackView alloc] init];
    profile.axis = UILayoutConstraintAxisVertical;
    profile.alignment = UIStackViewAlignmentCenter;
    profile.spacing = 6.0;

    UILabel *avatar = [[UILabel alloc] init];
    avatar.text = @"知";
    avatar.textAlignment = NSTextAlignmentCenter;
    avatar.textColor = [UIColor whiteColor];
    avatar.font = [UIFont systemFontOfSize:26.0 weight:UIFontWeightBold];
    avatar.backgroundColor = ZYAccentColor();
    avatar.layer.cornerRadius = 28.0;
    avatar.layer.borderWidth = 1.5;
    avatar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    avatar.clipsToBounds = YES;
    avatar.translatesAutoresizingMaskIntoConstraints = NO;
    [avatar.widthAnchor constraintEqualToConstant:56.0].active = YES;
    [avatar.heightAnchor constraintEqualToConstant:56.0].active = YES;
    [profile addArrangedSubview:avatar];

    UILabel *nameLabel = [[UILabel alloc] init];
    nameLabel.text = ZY_AUTHOR;
    nameLabel.textColor = ZYTextPrimaryColor();
    nameLabel.font = [UIFont systemFontOfSize:22.0 weight:UIFontWeightBold];
    [profile addArrangedSubview:nameLabel];

    UILabel *roleLabel = [[UILabel alloc] init];
    roleLabel.text = @"插件作者 · 独立开发者";
    roleLabel.textColor = ZYTextSecondaryColor();
    roleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    [profile addArrangedSubview:roleLabel];

    [stack addArrangedSubview:profile];
    [stack setCustomSpacing:16.0 afterView:profile];

    UIView *infoGroup = [self groupViewWithRows:@[
        [self infoRowWithTitle:@"版本" value:[NSString stringWithFormat:@"v%@", ZY_VERSION]],
        [self infoRowWithTitle:@"作者" value:ZY_AUTHOR],
        [self infoRowWithTitle:@"GitHub" value:[NSString stringWithFormat:@"@%@", ZY_GITHUB]],
        [self infoRowWithTitle:@"仓库" value:[NSString stringWithFormat:@"github.com/%@/%@", ZY_GITHUB, ZY_REPO]],
        [self infoRowWithTitle:@"适配" value:@"iOS 16.4.1 · iPhone 14 Pro（arm64 / arm64e）"],
        [self infoRowWithTitle:@"注入" value:@"TrollFools（TrollStore）/ 越狱注入（ElleKit）"],
    ]];
    [stack addArrangedSubview:infoGroup];

    UILabel *disclaimer = [self noteLabelWithText:
                           @"免责声明\n"
                           @"• 本插件仅供个人学习与技术研究使用，请勿用于商业用途或二次售卖。\n"
                           @"• Telegram Premium 是 Telegram 官方付费服务，请通过官方渠道订阅支持开发者。\n"
                           @"• 主列表置顶数量上限由服务器强制校验（免费 5 个 / 会员 10 个），本插件仅解除客户端层限制与付费墙拦截。\n"
                           @"• 使用本插件产生的任何账号风险由使用者自行承担。"];
    [stack addArrangedSubview:disclaimer];

    self.aboutView = scroll;
    return scroll;
}

@end

#pragma mark - Overlay window management

static ZYOverlayWindow *gOverlayWindow = nil;

static UIWindowScene *ZYActiveWindowScene(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

void ZYEnsureOverlayWindow(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ZYEnsureOverlayWindow();
        });
        return;
    }
    @try {
        UIWindowScene *scene = ZYActiveWindowScene();
        if (gOverlayWindow == nil) {
            if (scene != nil) {
                gOverlayWindow = [[ZYOverlayWindow alloc] initWithWindowScene:scene];
            } else {
                gOverlayWindow = [[ZYOverlayWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
            }
            gOverlayWindow.rootViewController = [[ZYOverlayRootViewController alloc] init];
            gOverlayWindow.windowLevel = UIWindowLevelAlert + 20.0;
            gOverlayWindow.backgroundColor = [UIColor clearColor];
            gOverlayWindow.hidden = NO;
            ZYLog(@"[ui] 悬浮窗已创建（windowScene=%@）", gOverlayWindow.windowScene != nil ? @"已绑定" : @"未就绪");
        } else {
            if (gOverlayWindow.windowScene == nil && scene != nil) {
                gOverlayWindow.windowScene = scene;
                ZYLog(@"[ui] 悬浮窗已补绑 windowScene");
            }
            gOverlayWindow.hidden = NO;
        }
    } @catch (NSException *exception) {
        ZYLog(@"[ui] 创建悬浮窗异常：%@", exception.reason ?: @"unknown");
    }
}
