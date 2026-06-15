// YLPModeButton.m
#import "YLPModeButton.h"

NSString *const kYLPModeChangedNotification = @"YLPModeChangedNotification";

static NSString *const kSuite = @"com.aspiro.TIDAL.youlyplus";
static NSString *const kModeKey = @"lyricsMode";

// -----------------------------------------------------------------------
// Mode C API
// -----------------------------------------------------------------------

YLPLyricsMode YLPCurrentMode(void) {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kSuite];
    NSInteger v = [d integerForKey:kModeKey];
    // Default + sanity clamp: Word (0) when unset or out of range.
    if (v < 0 || v > 3) return YLPLyricsModeWord;
    return (YLPLyricsMode)v;
}

void YLPSetMode(YLPLyricsMode mode) {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kSuite];
    [d setInteger:(NSInteger)mode forKey:kModeKey];
    NSLog(@"[YouLy+] mode set to: %@", YLPModeDisplayName(mode));
    // Post synchronously if on main thread, else dispatch to main.
    void (^post)(void) = ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:kYLPModeChangedNotification object:nil];
    };
    if ([NSThread isMainThread]) post();
    else dispatch_async(dispatch_get_main_queue(), post);
}

BOOL YLPShouldInjectExternal(void) {
    return YLPCurrentMode() != YLPLyricsModeOff;
}

BOOL YLPWordSyncEnabled(void) {
    YLPLyricsMode m = YLPCurrentMode();
    return m == YLPLyricsModeWord || m == YLPLyricsModeSyllable;
}

BOOL YLPIsSyllableMode(void) {
    return YLPCurrentMode() == YLPLyricsModeSyllable;
}

NSString *YLPModeDisplayName(YLPLyricsMode mode) {
    switch (mode) {
        case YLPLyricsModeWord:      return @"Word";
        case YLPLyricsModeSyllable:  return @"Syllable";
        case YLPLyricsModeLine:      return @"Line";
        case YLPLyricsModeOff:       return @"Off";
    }
    return @"?";
}

// -----------------------------------------------------------------------
// Button
// -----------------------------------------------------------------------

@implementation YLPModeButton {
    BOOL _registered;
}

+ (instancetype)sharedButton {
    static YLPModeButton *btn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ btn = [self buttonWithType:UIButtonTypeCustom]; });
    return btn;
}

- (instancetype)initWithFrame:(CGRect)frame {
    // Not called for buttonWithType:, but provide anyway.
    self = [super initWithFrame:frame];
    if (self) [self ylpCommonInit];
    return self;
}

- (void)awakeFromNib {
    [super awakeFromNib];
    [self ylpCommonInit];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    // Refresh label whenever we're added to a view hierarchy (mode might have
    // changed while we were detached).
    [self ylpUpdateLabel];
}

- (void)ylpCommonInit {
    if (_registered) return;
    _registered = YES;

    self.layer.cornerRadius = 17;
    self.layer.masksToBounds = YES;
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    self.layer.borderWidth = 0.5;

    self.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    [self setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [self setTitleColor:[UIColor colorWithWhite:1 alpha:0.5] forState:UIControlStateHighlighted];
    self.contentEdgeInsets = UIEdgeInsetsMake(6, 16, 6, 16);

    [self addTarget:self action:@selector(ylpHandleTap)
   forControlEvents:UIControlEventTouchUpInside];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(ylpModeChanged)
                                                 name:kYLPModeChangedNotification
                                               object:nil];
    [self ylpUpdateLabel];
}

- (void)dealloc {
    if (_registered) [[NSNotificationCenter defaultCenter] removeObserver:self];
}

// -----------------------------------------------------------------------
// Layout
// -----------------------------------------------------------------------

// Auto Layout uses intrinsicContentSize for width; height is constrained.
- (CGSize)intrinsicContentSize {
    NSString *title = YLPModeDisplayName(YLPCurrentMode());
    NSDictionary *attrs = @{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]};
    CGSize text = [title sizeWithAttributes:attrs];
    return CGSizeMake(ceil(text.width) + 32, 34);   // 16pt padding each side
}

- (void)addToView:(UIView *)view {
    if (!view) return;
    [self removeFromSuperview];
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self];

    if (@available(iOS 11.0, *)) {
        [NSLayoutConstraint activateConstraints:@[
            [self.topAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.topAnchor
                                         constant:14],
            [self.trailingAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.trailingAnchor
                                              constant:-14],
            [self.heightAnchor constraintEqualToConstant:34],
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [self.topAnchor constraintEqualToAnchor:view.topAnchor constant:14],
            [self.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-14],
            [self.heightAnchor constraintEqualToConstant:34],
        ]];
    }
    [self ylpUpdateLabel];
}

// -----------------------------------------------------------------------
// Interaction
// -----------------------------------------------------------------------

- (void)ylpHandleTap {
    // Cycle: Word → Syllable → Line → Off → Word → …
    YLPLyricsMode next;
    switch (YLPCurrentMode()) {
        case YLPLyricsModeWord:      next = YLPLyricsModeSyllable; break;
        case YLPLyricsModeSyllable:  next = YLPLyricsModeLine;     break;
        case YLPLyricsModeLine:      next = YLPLyricsModeOff;      break;
        case YLPLyricsModeOff:       next = YLPLyricsModeWord;     break;
    }
    NSLog(@"[YouLy+] mode: %@ → %@", YLPModeDisplayName(YLPCurrentMode()), YLPModeDisplayName(next));
    YLPSetMode(next);
}

- (void)ylpModeChanged {
    [self ylpUpdateLabel];
}

- (void)ylpUpdateLabel {
    NSString *title = YLPModeDisplayName(YLPCurrentMode());
    [self setTitle:title forState:UIControlStateNormal];
    [self invalidateIntrinsicContentSize];   // width follows text
}

@end
