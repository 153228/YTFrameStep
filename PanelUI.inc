#import <dlfcn.h>
#import "PanelLayout.inc"

static NSString *Text(id value, NSString *fallback) {
    return [value isKindOfClass:NSString.class] ? value : fallback;
}

static CGFloat Number(id value, CGFloat fallback, CGFloat lower, CGFloat upper) {
    if (![value isKindOfClass:NSNumber.class]) return fallback;
    CGFloat number = [value doubleValue];
    return isfinite(number) ? MIN(upper, MAX(lower, number)) : fallback;
}

static CGRect LayerFrame(NSDictionary *item) {
    return CGRectMake(Number(item[@"x"], 0, -1000, 2000), Number(item[@"y"], 0, -1000, 2000),
        Number(item[@"w"], 34, 1, 2000), Number(item[@"h"], 34, 1, 2000));
}

static UIColor *HexColor(id value) {
    NSString *hex = Text(value, @"");
    unsigned int rgb;
    if (hex.length != 7 || ![hex hasPrefix:@"#"]) return UIColor.whiteColor;
    NSScanner *scanner = [NSScanner scannerWithString:[hex substringFromIndex:1]];
    if (![scanner scanHexInt:&rgb] || !scanner.isAtEnd) return UIColor.whiteColor;
    return [UIColor colorWithRed:((rgb >> 16) & 255) / 255.0 green:((rgb >> 8) & 255) / 255.0
        blue:(rgb & 255) / 255.0 alpha:1];
}

static NSTextAlignment Alignment(NSDictionary *item, NSTextAlignment fallback) {
    NSString *value = Text(item[@"align"], @"");
    if ([value isEqual:@"left"]) return NSTextAlignmentLeft;
    if ([value isEqual:@"right"]) return NSTextAlignmentRight;
    if ([value isEqual:@"center"]) return NSTextAlignmentCenter;
    return fallback;
}

static NSUInteger WeightIndex(id value, NSUInteger fallback) {
    NSArray<NSString *> *names = @[@"ultralight", @"thin", @"light", @"regular", @"medium", @"semibold", @"bold", @"heavy", @"black"];
    NSUInteger index = [names indexOfObject:Text(value, @"")];
    return index == NSNotFound ? fallback : index;
}

static UIFontWeight TextWeight(id value) {
    const UIFontWeight weights[] = {UIFontWeightUltraLight, UIFontWeightThin, UIFontWeightLight, UIFontWeightRegular,
        UIFontWeightMedium, UIFontWeightSemibold, UIFontWeightBold, UIFontWeightHeavy, UIFontWeightBlack};
    return weights[WeightIndex(value, 4)];
}

static UIImage *Symbol(NSString *name, CGFloat pointSize, id weight) {
    const UIImageSymbolWeight weights[] = {UIImageSymbolWeightUltraLight, UIImageSymbolWeightThin, UIImageSymbolWeightLight,
        UIImageSymbolWeightRegular, UIImageSymbolWeightMedium, UIImageSymbolWeightSemibold, UIImageSymbolWeightBold,
        UIImageSymbolWeightHeavy, UIImageSymbolWeightBlack};
    return [UIImage systemImageNamed:name withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:pointSize weight:weights[WeightIndex(weight, 5)]]];
}

static NSString *SymbolStateKey(BOOL active) { return active ? @"active" : @"normal"; }

static UIColor *SymbolStyleTint(NSDictionary *style, UIColor *fallback) {
    return [style[@"colors"] firstObject] ? HexColor([style[@"colors"] firstObject]) : fallback;
}

static UIImage *StyledSymbol(NSString *name, CGFloat pointSize, id weight, NSDictionary *style) {
    UIImage *image = Symbol(name, pointSize, weight);
    if (!style || !image) return image;
    NSString *mode = style[@"mode"];
    UIColor *tint = SymbolStyleTint(style, UIColor.whiteColor);
    UIImageSymbolConfiguration *configuration = nil;
    if ([mode isEqual:@"multicolor"]) configuration = [UIImageSymbolConfiguration configurationPreferringMulticolor];
    else if ([mode isEqual:@"hierarchical"]) configuration = [UIImageSymbolConfiguration configurationWithHierarchicalColor:tint];
    else if ([mode isEqual:@"palette"]) {
        NSMutableArray<UIColor *> *colors = [NSMutableArray array];
        for (NSString *hex in style[@"colors"]) [colors addObject:HexColor(hex)];
        if (colors.count) configuration = [UIImageSymbolConfiguration configurationWithPaletteColors:colors];
    } else {
        UIImage *monochrome = [image imageByApplyingSymbolConfiguration:UIImageSymbolConfiguration.configurationPreferringMonochrome];
        return [(monochrome ?: image) imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    return configuration ? ([image imageByApplyingSymbolConfiguration:configuration] ?: image) : image;
}

static NSArray *ClipHeaderTintColors(CGFloat opacity, CGFloat exponent, CGFloat fraction) {
    NSMutableArray *colors = [NSMutableArray arrayWithCapacity:65];
    for (NSUInteger step = 0; step <= 64; step++) {
        CGFloat t = pow(step / 64.0 * fraction, exponent);
        [colors addObject:(id)[UIColor colorWithWhite:0 alpha:opacity * (1 - t * t * (3 - 2 * t))].CGColor];
    }
    return colors;
}

static void ApplyIconShadow(CALayer *layer, NSDictionary *style) {
    CGFloat radius = Number(style[@"radius"], 3, 0, 40);
    CGFloat opacity = Number(style[@"opacity"], 0.55, 0, 1);
    layer.shadowColor = UIColor.blackColor.CGColor;
    layer.shadowOffset = CGSizeZero;
    layer.shadowRadius = radius;
    layer.shadowOpacity = radius > 0 ? opacity : 0;
    layer.masksToBounds = NO;
}

static NSDictionary *DefaultRelaySettings(CGSize buttonSize) {
    return @{@"pointSize": @20, @"weight": @"regular", @"extensionSlots": @0.5, @"durationSeconds": @0.24,
             @"buttonWidthPt": @(buttonSize.width), @"buttonHeightPt": @(buttonSize.height),
             @"tracks": @[
        @{@"startSlot": @0.5, @"endSlot": @1.5, @"startScale": @1, @"endScale": @0, @"startAlpha": @1, @"endAlpha": @0},
        @{@"startSlot": @-0.5, @"endSlot": @0.5, @"startScale": @1, @"endScale": @1, @"startAlpha": @1, @"endAlpha": @1},
        @{@"startSlot": @-1.5, @"endSlot": @-0.5, @"startScale": @0, @"endScale": @1, @"startAlpha": @0, @"endAlpha": @1}
    ]};
}

static CGFloat RelayLerp(CGFloat start, CGFloat end, CGFloat progress) {
    return start + (end - start) * progress;
}

@interface YTPanelButton : UIButton
@property(nonatomic, strong) UIImageView *glyph;
@property(nonatomic, copy) NSString *weight, *alternateWeight, *displayedSymbol;
@property(nonatomic, copy) NSString *designSymbol;
@property(nonatomic, copy) NSArray<NSString *> *stateSymbols;
@property(nonatomic, copy) NSDictionary *symbolStyles, *symbolChoices, *markBadgeStyles;
@property(nonatomic, strong) UIImageView *markBadgeView;
@property(nonatomic) BOOL showingActive;
@property(nonatomic, copy) NSString *fallbackSymbol;
@property(nonatomic, copy) NSString *clipID;
@property(nonatomic) CGFloat designOpacity;
@property(nonatomic) NSUInteger feedbackGeneration;
@property(nonatomic) NSInteger badgeStage;
@property(nonatomic) CGFloat pointSize;
@property(nonatomic) BOOL fit;
@property(nonatomic) NSTextAlignment alignment;
@property(nonatomic, copy) NSString *verticalAlignment;
@property(nonatomic, strong) UIView *relayView, *relayShadowView;
@property(nonatomic, copy) NSDictionary *iconShadowStyle;
@property(nonatomic, copy) NSArray<UIImageView *> *relayTriangles;
@property(nonatomic, strong) CADisplayLink *relayDisplayLink;
@property(nonatomic) CFTimeInterval relayStartTime;
@property(nonatomic) CFTimeInterval relayDuration;
@property(nonatomic) NSInteger relayDirection;
@property(nonatomic) CGRect relayPairFrame;
@property(nonatomic, copy) NSDictionary *relaySettings;
- (CGRect)triangleRelayFrame;
- (void)applyRelaySettings:(NSDictionary *)settings;
- (void)configureTriangleRelay:(NSInteger)direction;
- (void)playTriangleRelayAtSpeed:(double)speed;
- (void)resetTriangleRelay;
- (void)setSymbolName:(NSString *)name;
- (UIImage *)styledImageNamed:(NSString *)name active:(BOOL)active;
- (void)applySymbolTintForActive:(BOOL)active;
- (void)setSymbolName:(NSString *)name active:(BOOL)active;
- (void)configureIconShadow:(NSDictionary *)style;
@end

@interface YTPanelButton (PanelActions)
- (void)playAcceptedEffect;
@end

@implementation YTPanelButton
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    _designOpacity = 1;
    _glyph = [[UIImageView alloc] init];
    [self addTarget:self action:@selector(playAcceptedEffect) forControlEvents:UIControlEventTouchUpInside];
    _glyph.userInteractionEnabled = NO;
    _glyph.contentMode = UIViewContentModeScaleAspectFit;
    [self addSubview:_glyph];
    return self;
}
- (UIImage *)styledImageNamed:(NSString *)name active:(BOOL)active {
    NSString *weight = active && self.alternateWeight.length ? self.alternateWeight : self.weight;
    return StyledSymbol(name, self.pointSize, weight, self.symbolStyles[SymbolStateKey(active)]);
}
- (void)applySymbolTintForActive:(BOOL)active {
    UIColor *tint = SymbolStyleTint(self.symbolStyles[SymbolStateKey(active)], self.tintColor);
    self.glyph.tintColor = tint;
    self.relayView.tintColor = tint;
    for (UIImageView *triangle in self.relayTriangles) triangle.tintColor = tint;
}
- (void)setSymbolName:(NSString *)name { [self setSymbolName:name active:NO]; }
- (void)setSymbolName:(NSString *)name active:(BOOL)active {
    self.displayedSymbol = name;
    [self applySymbolTintForActive:active];
    self.glyph.image = [self styledImageNamed:name active:active] ?: Symbol(@"questionmark", self.pointSize, self.weight);
    self.showingActive = active;
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = self.glyph.image.size;
    if (size.width <= 0 || size.height <= 0) return;
    CGFloat scale = MIN(self.bounds.size.width / size.width, self.bounds.size.height / size.height);
    BOOL centered = ![self.verticalAlignment isEqual:@"top"] && ![self.verticalAlignment isEqual:@"bottom"];
    if (centered && !self.fit && scale >= 1 && self.alignment == NSTextAlignmentCenter) {
        // Keep the viewport fixed during native replacement, even when the
        // outgoing triangle and incoming pause bars have different widths.
        self.glyph.contentMode = UIViewContentModeCenter;
        self.glyph.frame = self.bounds;
        if (self.relayView) [self layoutTriangleRelay];
        return;
    }
    self.glyph.contentMode = UIViewContentModeScaleAspectFit;
    if (!self.fit) scale = MIN(1, scale);
    CGSize drawn = CGSizeMake(size.width * scale, size.height * scale);
    CGFloat x = self.alignment == NSTextAlignmentLeft ? 0 : self.alignment == NSTextAlignmentRight ?
        self.bounds.size.width - drawn.width : (self.bounds.size.width - drawn.width) / 2;
    CGFloat y = [self.verticalAlignment isEqual:@"top"] ? 0 :
        [self.verticalAlignment isEqual:@"bottom"] ? self.bounds.size.height - drawn.height :
        (self.bounds.size.height - drawn.height) / 2;
    self.glyph.frame = CGRectMake(x,y,drawn.width,drawn.height);
    if (self.relayView) [self layoutTriangleRelay];
}

- (void)configureTriangleRelay:(NSInteger)direction {
    if (self.relayDirection == direction) return;
    [self resetTriangleRelay];
    self.relayDirection = direction;
    if (!direction) {
        [self.relayShadowView removeFromSuperview];
        self.relayShadowView = nil;
        self.relayView = nil;
        self.relayTriangles = nil;
        self.glyph.hidden = NO;
        return;
    }
    self.relaySettings = self.relaySettings ?: DefaultRelaySettings(self.bounds.size);
    NSDictionary *settings = self.relaySettings;
    UIImage *image = Symbol(@"play.fill", [settings[@"pointSize"] doubleValue], settings[@"weight"]);
    if (!image || image.size.width <= 0 || image.size.height <= 0) {
        self.relayDirection = 0;
        return;
    }
    // Mask the moving glyphs inside the relay view. Its parent casts the
    // shadow from that silhouette and leaves the blurred edges free to spread.
    UIView *shadowView = [[UIView alloc] initWithFrame:self.bounds];
    shadowView.userInteractionEnabled = NO;
    if (self.iconShadowStyle) ApplyIconShadow(shadowView.layer, self.iconShadowStyle);
    UIView *view = [[UIView alloc] initWithFrame:shadowView.bounds];
    view.userInteractionEnabled = NO;
    view.clipsToBounds = YES;
    NSMutableArray<UIImageView *> *triangles = [NSMutableArray arrayWithCapacity:3];
    for (NSUInteger i = 0; i < 3; i++) {
        UIImageView *triangle = [[UIImageView alloc] initWithImage:image];
        triangle.contentMode = UIViewContentModeCenter;
        triangle.userInteractionEnabled = NO;
        [view addSubview:triangle];
        [triangles addObject:triangle];
    }
    self.relayView = view;
    self.relayShadowView = shadowView;
    self.relayTriangles = triangles;
    self.relayPairFrame = CGRectNull;
    [shadowView addSubview:view];
    [self addSubview:shadowView];
    self.glyph.hidden = YES;
    [self setNeedsLayout];
}

- (void)applyRelaySettings:(NSDictionary *)settings {
    NSDictionary *previous = self.relaySettings;
    if ([previous isEqualToDictionary:settings]) return;
    self.relaySettings = settings;
    NSInteger direction = self.relayDirection;
    if (!direction) return;
    if ([previous[@"pointSize"] isEqual:settings[@"pointSize"]] && [previous[@"weight"] isEqual:settings[@"weight"]]) {
        [self resetTriangleRelay];
    } else {
        [self configureTriangleRelay:0];
        [self configureTriangleRelay:direction];
    }
}

- (CGPoint)relayCenterAtSlot:(CGFloat)slot {
    CGRect pair = self.relayPairFrame;
    return CGPointMake(CGRectGetMidX(pair) + slot * self.relayDirection * (pair.size.width / 2), CGRectGetMidY(pair));
}

- (CGRect)triangleRelayFrame {
    NSDictionary *settings = self.relaySettings ?: DefaultRelaySettings(self.bounds.size);
    CGFloat slot = self.relayPairFrame.size.width / 2;
    CGFloat padding = [settings[@"extensionSlots"] doubleValue] * slot;
    // Keep the horizontal experiment independent of the vertical shadow margin.
    return CGRectInset(self.relayPairFrame, -padding, -self.relayPairFrame.size.height);
}

- (void)positionTriangleRelayInView:(UIView *)host {
    CGRect frame = [self triangleRelayFrame];
    self.relayShadowView.frame = [self convertRect:frame toView:host];
    self.relayView.frame = self.relayShadowView.bounds;
    self.relayView.bounds = frame;
}

- (void)layoutTriangleRelay {
    CGRect bounds = self.bounds;
    CGSize size = self.relayTriangles.firstObject.image.size;
    CGFloat width = 2 * size.width;
    CGFloat x = self.alignment == NSTextAlignmentLeft ? CGRectGetMinX(bounds) :
        self.alignment == NSTextAlignmentRight ? CGRectGetMaxX(bounds) - width : CGRectGetMidX(bounds) - width / 2;
    CGRect pair = CGRectMake(x, CGRectGetMidY(bounds) - size.height / 2, width, size.height);
    if (CGRectEqualToRect(pair, self.relayPairFrame)) return;

    self.relayPairFrame = pair;
    for (UIImageView *view in self.relayTriangles) view.bounds = (CGRect){CGPointZero, size};
    [self resetTriangleRelay];
}

- (void)setRelayTriangle:(NSUInteger)index slot:(CGFloat)slot scale:(CGFloat)scale alpha:(CGFloat)alpha {
    UIImageView *triangle = self.relayTriangles[index];
    triangle.center = [self relayCenterAtSlot:slot];
    // Hide the zero-size endpoints without setting a singular transform.
    triangle.hidden = scale == 0;
    CGFloat visibleScale = triangle.hidden ? 1 : scale;
    triangle.transform = CGAffineTransformMakeScale(self.relayDirection * visibleScale, visibleScale);
    triangle.alpha = alpha;
}

- (void)showTriangleRelayAtProgress:(CGFloat)progress {
    NSDictionary *settings = self.relaySettings ?: DefaultRelaySettings(self.bounds.size);
    NSArray *tracks = settings[@"tracks"];
    [UIView performWithoutAnimation:^{
        for (NSUInteger index = 0; index < tracks.count; index++) {
            NSDictionary *track = tracks[index];
            CGFloat slot = RelayLerp([track[@"startSlot"] doubleValue], [track[@"endSlot"] doubleValue], progress);
            CGFloat scale = RelayLerp([track[@"startScale"] doubleValue], [track[@"endScale"] doubleValue], progress);
            CGFloat alpha = RelayLerp([track[@"startAlpha"] doubleValue], [track[@"endAlpha"] doubleValue], progress);
            [self setRelayTriangle:index slot:slot scale:scale alpha:alpha];
        }
    }];
}

- (UIView *)triangleRelayAnimationHost {
    UIView *host = self;
    for (UIView *ancestor = self; ancestor.superview; ancestor = ancestor.superview) {
        if (!ancestor.clipsToBounds) continue;
        CGRect frame = [self convertRect:[self triangleRelayFrame] toView:ancestor];
        CGRect bounds = ancestor.bounds;
        if (CGRectGetMinX(frame) < CGRectGetMinX(bounds) || CGRectGetMaxX(frame) > CGRectGetMaxX(bounds)) {
            host = ancestor.superview;
        }
    }
    return host;
}

- (BOOL)positionPlayingTriangleRelay {
    UIView *host = self.relayShadowView.superview;
    CGFloat opacity = 1;
    for (UIView *ancestor = self; ancestor && ancestor != host; ancestor = ancestor.superview) {
        if (ancestor.hidden) return NO;
        opacity *= ancestor.alpha;
        // A relay lifted past a horizontal clip still follows the scroll viewport vertically.
        if (ancestor.clipsToBounds) {
            CGPoint center = CGPointMake(CGRectGetMidX(self.relayPairFrame), CGRectGetMidY(self.relayPairFrame));
            CGFloat y = [self convertPoint:center toView:ancestor].y;
            if (y < CGRectGetMinY(ancestor.bounds) || y > CGRectGetMaxY(ancestor.bounds)) return NO;
        }
    }
    self.relayShadowView.alpha = opacity;
    [self positionTriangleRelayInView:host];
    return YES;
}

- (void)resetTriangleRelay {
    [self.relayDisplayLink invalidate];
    self.relayDisplayLink = nil;
    if (CGRectIsNull(self.relayPairFrame) || self.relayTriangles.count != 3) return;
    if (self.relayShadowView.superview != self) [self addSubview:self.relayShadowView];
    [self applySymbolTintForActive:self.showingActive];
    self.relayShadowView.alpha = 1;
    [self positionTriangleRelayInView:self];
    [self showTriangleRelayAtProgress:0];
}

- (void)updateTriangleRelay:(CADisplayLink *)displayLink {
    CFTimeInterval elapsed = displayLink.targetTimestamp - self.relayStartTime;
    if (elapsed >= self.relayDuration || ![self positionPlayingTriangleRelay]) {
        // The final pair is visually identical to the resting pair.
        [self resetTriangleRelay];
        return;
    }
    CGFloat time = MAX(0, elapsed / self.relayDuration);
    CGFloat progress = time * time * (3 - 2 * time);
    [self showTriangleRelayAtProgress:progress];
}

- (void)playTriangleRelayAtSpeed:(double)speed {
    if (!self.relayView) return;
    [self layoutIfNeeded];
    [self resetTriangleRelay];
    if (CGRectIsEmpty(self.relayPairFrame) || UIAccessibilityIsReduceMotionEnabled() || !self.window) return;

    UIView *host = [self triangleRelayAnimationHost];
    if (host != self) {
        [self applySymbolTintForActive:self.showingActive];
        [host addSubview:self.relayShadowView];
        if (![self positionPlayingTriangleRelay]) {
            [self resetTriangleRelay];
            return;
        }
    }
    NSDictionary *settings = self.relaySettings ?: DefaultRelaySettings(self.bounds.size);
    self.relayDuration = [settings[@"durationSeconds"] doubleValue] / speed;
    self.relayStartTime = CACurrentMediaTime();
    self.relayDisplayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(updateTriangleRelay:)];
    [self.relayDisplayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window && self.relayDisplayLink) [self resetTriangleRelay];
}

- (void)configureIconShadow:(NSDictionary *)style {
    self.iconShadowStyle = style ?: @{};
    ApplyIconShadow(self.glyph.layer, self.iconShadowStyle);
    if (self.relayShadowView) ApplyIconShadow(self.relayShadowView.layer, self.iconShadowStyle);
}
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    BOOL saveFeedback = self.feedbackGeneration != 0;
    self.alpha = self.designOpacity * (enabled || saveFeedback ? 1 : 0.32);
}
@end
@class NSSymbolEffect, NSSymbolEffectOptions, NSSymbolContentTransition;
@interface UIImageView (PanelSymbolEffectAPI)
- (void)removeAllSymbolEffects;
- (void)addSymbolEffect:(NSSymbolEffect *)effect options:(NSSymbolEffectOptions *)options animated:(BOOL)animated;
- (void)setSymbolImage:(UIImage *)image withContentTransition:(NSSymbolContentTransition *)transition options:(NSSymbolEffectOptions *)options;
@end

typedef NS_ENUM(NSInteger, EffectKind) {
    EffectOnce, EffectAppear, EffectDisappear, EffectReplace, EffectHeld
};

typedef struct {
    NSString *key;
    NSString *title;
    NSString *type;
    NSString *factory;
    EffectKind kind;
    BOOL scope;
} EffectSpec;

static const EffectSpec Effects[] = {
    {@"bounce", @"弹跳 · 默认", @"NSSymbolBounceEffect", @"effect", EffectOnce, YES},
    {@"bounce.up", @"弹跳 · 向上", @"NSSymbolBounceEffect", @"bounceUpEffect", EffectOnce, YES},
    {@"bounce.down", @"弹跳 · 向下", @"NSSymbolBounceEffect", @"bounceDownEffect", EffectOnce, YES},
    {@"pulse", @"脉冲 Pulse", @"NSSymbolPulseEffect", @"effect", EffectOnce, YES},
    {@"wiggle", @"摆动 · 默认", @"NSSymbolWiggleEffect", @"effect", EffectOnce, YES},
    {@"wiggle.left", @"摆动 · 左", @"NSSymbolWiggleEffect", @"wiggleLeftEffect", EffectOnce, YES},
    {@"wiggle.right", @"摆动 · 右", @"NSSymbolWiggleEffect", @"wiggleRightEffect", EffectOnce, YES},
    {@"wiggle.up", @"摆动 · 上", @"NSSymbolWiggleEffect", @"wiggleUpEffect", EffectOnce, YES},
    {@"wiggle.down", @"摆动 · 下", @"NSSymbolWiggleEffect", @"wiggleDownEffect", EffectOnce, YES},
    {@"wiggle.forward", @"摆动 · 顺阅读方向", @"NSSymbolWiggleEffect", @"wiggleForwardEffect", EffectOnce, YES},
    {@"wiggle.backward", @"摆动 · 逆阅读方向", @"NSSymbolWiggleEffect", @"wiggleBackwardEffect", EffectOnce, YES},
    {@"wiggle.clockwise", @"摆动 · 顺时针", @"NSSymbolWiggleEffect", @"wiggleClockwiseEffect", EffectOnce, YES},
    {@"wiggle.counterclockwise", @"摆动 · 逆时针", @"NSSymbolWiggleEffect", @"wiggleCounterClockwiseEffect", EffectOnce, YES},
    {@"rotate", @"旋转 · 默认", @"NSSymbolRotateEffect", @"effect", EffectOnce, YES},
    {@"rotate.clockwise", @"旋转 · 顺时针", @"NSSymbolRotateEffect", @"rotateClockwiseEffect", EffectOnce, YES},
    {@"rotate.counterclockwise", @"旋转 · 逆时针", @"NSSymbolRotateEffect", @"rotateCounterClockwiseEffect", EffectOnce, YES},
    {@"breathe", @"呼吸 · 默认", @"NSSymbolBreatheEffect", @"effect", EffectOnce, YES},
    {@"breathe.plain", @"呼吸 · 普通", @"NSSymbolBreatheEffect", @"breathePlainEffect", EffectOnce, YES},
    {@"breathe.pulse", @"呼吸 · 脉冲", @"NSSymbolBreatheEffect", @"breathePulseEffect", EffectOnce, YES},
    {@"variableColor", @"可变颜色 Variable Color", @"NSSymbolVariableColorEffect", @"effect", EffectOnce, NO},
    {@"appear", @"出现 · 默认", @"NSSymbolAppearEffect", @"effect", EffectAppear, YES},
    {@"appear.up", @"出现 · 放大", @"NSSymbolAppearEffect", @"appearUpEffect", EffectAppear, YES},
    {@"appear.down", @"出现 · 缩小", @"NSSymbolAppearEffect", @"appearDownEffect", EffectAppear, YES},
    {@"disappear", @"消失 · 默认", @"NSSymbolDisappearEffect", @"effect", EffectDisappear, YES},
    {@"disappear.up", @"消失 · 放大", @"NSSymbolDisappearEffect", @"disappearUpEffect", EffectDisappear, YES},
    {@"disappear.down", @"消失 · 缩小", @"NSSymbolDisappearEffect", @"disappearDownEffect", EffectDisappear, YES},
    {@"drawOn", @"描入 Draw On", @"NSSymbolDrawOnEffect", @"effect", EffectAppear, YES},
    {@"drawOff", @"描出 Draw Off", @"NSSymbolDrawOffEffect", @"effect", EffectDisappear, YES},
    {@"scale", @"缩放 · 默认", @"NSSymbolScaleEffect", @"effect", EffectHeld, YES},
    {@"scale.up", @"缩放 · 放大", @"NSSymbolScaleEffect", @"scaleUpEffect", EffectHeld, YES},
    {@"scale.down", @"缩放 · 缩小", @"NSSymbolScaleEffect", @"scaleDownEffect", EffectHeld, YES},
    {@"replace.automatic", @"自动过渡 Automatic", @"NSSymbolAutomaticContentTransition", @"transition", EffectReplace, NO},
    {@"replace.magic", @"智能替换 Magic Replace", @"NSSymbolReplaceContentTransition", @"magicTransitionWithFallback:", EffectReplace, NO},
    {@"drawOff.reversed", @"描出 · 反向笔画", @"NSSymbolDrawOffEffect", @"effect", EffectDisappear, YES},
    {@"replace", @"替换 · 默认", @"NSSymbolReplaceContentTransition", @"transition", EffectReplace, YES},
    {@"replace.downUp", @"替换 · 缩小再放大", @"NSSymbolReplaceContentTransition", @"replaceDownUpTransition", EffectReplace, YES},
    {@"replace.upUp", @"替换 · 两边都放大", @"NSSymbolReplaceContentTransition", @"replaceUpUpTransition", EffectReplace, YES},
    {@"replace.offUp", @"替换 · 原图消失后放大", @"NSSymbolReplaceContentTransition", @"replaceOffUpTransition", EffectReplace, YES},
};
static const NSUInteger EffectCount = sizeof Effects / sizeof Effects[0];

static id EffectMessage(id object, NSString *method) {
    SEL selector = NSSelectorFromString(method);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static id NativeEffect(const EffectSpec *spec) {
    if (!spec) return nil;
    Class type = NSClassFromString(spec->type);
    if ([spec->key isEqual:@"replace.magic"]) {
        SEL selector = NSSelectorFromString(spec->factory);
        id fallback = EffectMessage(type, @"replaceDownUpTransition");
        return [type respondsToSelector:selector] && fallback ?
            ((id (*)(id, SEL, id))objc_msgSend)(type, selector, fallback) : fallback;
    }
    id effect = EffectMessage(type, spec->factory);
    if ([spec->key isEqual:@"drawOff.reversed"]) return EffectMessage(effect, @"effectWithReversed");
    return effect;
}

static const EffectSpec *EffectNamed(NSString *key) {
    for (NSUInteger i = 0; i < EffectCount; i++) {
        if ([Effects[i].key isEqualToString:key]) return &Effects[i];
    }
    return NULL;
}


static void LoadSymbolFramework(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/Symbols.framework/Symbols", RTLD_LAZY | RTLD_LOCAL);
    });
}

static NSDictionary *EffectScopeMethods(const EffectSpec *spec) {
    if ([spec->key isEqual:@"variableColor"]) return @{
        @"iterative": @[@"effectWithIterative"], @"cumulative": @[@"effectWithCumulative"],
        @"iterativeReversing": @[@"effectWithIterative", @"effectWithReversing"],
        @"cumulativeReversing": @[@"effectWithCumulative", @"effectWithReversing"]};
    if (!spec->scope) return @{};
    NSString *prefix = spec->kind == EffectReplace ? @"transitionWith" : @"effectWith";
    return @{@"byLayer": @[[prefix stringByAppendingString:@"ByLayer"]],
        @"whole": @[[prefix stringByAppendingString:@"WholeSymbol"]],
        @"individually": @[[prefix stringByAppendingString:@"Individually"]]};
}

static id NativeEffectPlaybackOptions(double speed, BOOL repeat) {
    Class optionsClass = NSClassFromString(@"NSSymbolEffectOptions");
    id options = EffectMessage(optionsClass, repeat ? @"optionsWithRepeating" : @"optionsWithNonRepeating");
    SEL selector = NSSelectorFromString(@"optionsWithSpeed:");
    if ([options respondsToSelector:selector])
        return ((id (*)(id, SEL, double))objc_msgSend)(options, selector, speed);
    if ([optionsClass respondsToSelector:selector])
        return ((id (*)(id, SEL, double))objc_msgSend)(optionsClass, selector, speed);
    return options;
}

static id NativeEffectOptions(double speed) {
    return NativeEffectPlaybackOptions(speed, NO);
}

static BOOL ApplyPanelSymbolReplacement(YTPanelButton *button, NSString *symbol, BOOL active,
    const EffectSpec *spec, NSString *scope, double speed) {
    LoadSymbolFramework();
    UIImageView *glyph = button.glyph;
    if (![glyph respondsToSelector:@selector(setSymbolImage:withContentTransition:options:)]) return NO;
    id transition = NativeEffect(spec);
    if ([scope isEqual:@"byLayer"]) transition = EffectMessage(transition, @"transitionWithByLayer") ?: transition;
    else if ([scope isEqual:@"whole"]) transition = EffectMessage(transition, @"transitionWithWholeSymbol") ?: transition;
    UIImage *image = [button styledImageNamed:symbol active:active];
    if (!transition || !image || !glyph.image) return NO;

    // UIKit needs the outgoing glyph still installed when the transition begins.
    [button applySymbolTintForActive:active];
    [glyph setSymbolImage:image withContentTransition:transition options:NativeEffectOptions(speed)];
    button.displayedSymbol = symbol;
    button.showingActive = active;
    [button setNeedsLayout];
    return YES;
}

typedef NS_ENUM(NSInteger, PanelMarkStage) {
    PanelMarkEmpty, PanelMarkWaiting, PanelMarkComplete
};
static void StopMarkBadge(YTPanelButton *button) {
    UIImageView *badge = button.markBadgeView;
    if ([badge respondsToSelector:@selector(removeAllSymbolEffects)]) [badge removeAllSymbolEffects];
    [badge removeFromSuperview];
    button.markBadgeView = nil;
}

static void UpdateMarkBadge(YTPanelButton *button, PanelMarkStage stage) {
    if (button.badgeStage == stage) return;
    button.badgeStage = stage;
    if (stage == PanelMarkEmpty) {
        StopMarkBadge(button);
        return;
    }
    BOOL waiting = stage == PanelMarkWaiting;
    NSDictionary *style = button.markBadgeStyles[waiting ? @"waiting" : @"complete"];
    CGFloat size = [style[@"pointSize"] doubleValue];
    NSDictionary *color = style[@"symbolColor"];
    UIImage *image = StyledSymbol(style[@"symbol"], size, @"black", color);
    if (!image) image = StyledSymbol(waiting ? @"exclamationmark" : @"checkmark", size, @"black", color);
    if (!image) return;
    CGPoint center = CGPointMake(CGRectGetMidX(button.bounds) + [style[@"x"] doubleValue],
        CGRectGetMidY(button.bounds) + [style[@"y"] doubleValue]);
    NSDictionary *animation = style[@"animation"];
    const EffectSpec *spec = EffectNamed(animation[@"effect"]);
    BOOL animated = spec && !UIAccessibilityIsReduceMotionEnabled();
    UIImageView *badge = button.markBadgeView;
    BOOL hadBadge = badge != nil && !waiting;
    if (!hadBadge) {
        StopMarkBadge(button);
        badge = [UIImageView new];
        badge.contentMode = UIViewContentModeScaleAspectFit;
        badge.userInteractionEnabled = NO;
        button.markBadgeView = badge;
        [button addSubview:badge];
    } else if ([badge respondsToSelector:@selector(removeAllSymbolEffects)]) {
        [badge removeAllSymbolEffects];
    }

    LoadSymbolFramework();
    badge.tintColor = SymbolStyleTint(color, waiting ? UIColor.systemYellowColor : UIColor.systemGreenColor);
    double speed = [animation[@"speed"] doubleValue];
    id effect = animated ? NativeEffect(spec) : nil;
    if (effect) {
        for (NSString *method in EffectScopeMethods(spec)[animation[@"scope"]])
            effect = EffectMessage(effect, method) ?: effect;
    }
    void (^positionBadge)(void) = ^{
        badge.center = center;
        badge.bounds = (CGRect){CGPointZero, image.size};
    };
    id options = effect ? NativeEffectPlaybackOptions(speed, [animation[@"repeat"] boolValue]) : nil;
    if (hadBadge && effect && spec->kind == EffectReplace &&
        [badge respondsToSelector:@selector(setSymbolImage:withContentTransition:options:)]) {
        [badge setSymbolImage:image withContentTransition:effect options:options];
        [UIView animateWithDuration:0.25 / speed animations:positionBadge];
    } else {
        badge.image = image;
        positionBadge();
        if (effect && spec->kind != EffectReplace && [badge respondsToSelector:@selector(addSymbolEffect:options:animated:)]) {
            if (spec->kind == EffectAppear) {
                id hide = NativeEffect(EffectNamed(@"disappear"));
                if (hide) [badge addSymbolEffect:hide options:NativeEffectOptions(1) animated:NO];
            }
            [badge addSymbolEffect:effect options:options animated:YES];
        }
    }
    if (waiting) return;

    __weak YTPanelButton *weakButton = button;
    __weak UIImageView *weakBadge = badge;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.85, animated ? 0.65 / speed : 0.85) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YTPanelButton *target = weakButton;
        UIImageView *completedBadge = weakBadge;
        if (!completedBadge || target.markBadgeView != completedBadge) return;
        if (animated) {
            [UIView animateWithDuration:0.2 animations:^{ completedBadge.alpha = 0; } completion:^(__unused BOOL finished) {
                if (target.markBadgeView == completedBadge) StopMarkBadge(target);
            }];
        } else StopMarkBadge(target);
    });
}


static NSDictionary *PanelPage(NSString *page) {
    static NSDictionary *pages;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *data = [EmbeddedPanelLayout dataUsingEncoding:NSUTF8StringEncoding];
        pages = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    });
    return pages[page];
}

static NSDictionary *PanelItem(NSString *page, NSString *name) {
    return PanelPage(page)[@"items"][name];
}

static CGSize PanelPageSize(NSString *page) {
    NSDictionary *layout = PanelPage(page);
    return CGSizeMake([layout[@"width"] doubleValue], [layout[@"height"] doubleValue]);
}

static void RunPanelIconEffect(UIImageView *glyph, NSDictionary *choice) {
    if (!choice || !glyph.window || UIAccessibilityIsReduceMotionEnabled()) return;
    LoadSymbolFramework();
    const EffectSpec *spec = EffectNamed(choice[@"effect"]);
    if (!spec || spec->kind == EffectReplace ||
        ![glyph respondsToSelector:@selector(addSymbolEffect:options:animated:)]) return;
    id effect = NativeEffect(spec);
    for (NSString *method in EffectScopeMethods(spec)[choice[@"scope"]]) {
        effect = EffectMessage(effect, method) ?: effect;
    }
    if (!effect) return;
    if ([glyph respondsToSelector:@selector(removeAllSymbolEffects)]) [glyph removeAllSymbolEffects];
    [glyph addSymbolEffect:effect options:NativeEffectOptions(Number(choice[@"speed"], 1, 0.1, 10)) animated:YES];
}

@implementation YTPanelButton (PanelActions)
- (void)playAcceptedEffect {
    NSDictionary *choice = self.symbolChoices[@"forward"];
    if (![choice[@"trigger"] isEqual:@"tapAccepted"]) return;
    NSString *effect = choice[@"effect"];
    if ([effect isEqual:@"custom.triangleRelay"]) {
        [self playTriangleRelayAtSpeed:Number(choice[@"speed"], 1, 0.1, 10)];
    } else {
        RunPanelIconEffect(self.glyph, choice);
    }
}
@end

static void SetPanelButtonState(UIButton *control, BOOL active, NSString *label) {
    if (!control) return;
    YTPanelButton *button = (YTPanelButton *)control;
    control.accessibilityLabel = label;
    NSArray *symbols = button.stateSymbols;
    active = active && symbols.count > 1;
    NSString *symbol = active ? symbols[1] : symbols.firstObject ?: button.fallbackSymbol;
    BOOL changed = button.showingActive != active;
    if (button.glyph.image && !changed) return;
    NSDictionary *choice = button.symbolChoices[active ? @"forward" : @"reverse"] ?: button.symbolChoices[@"forward"];
    const EffectSpec *spec = EffectNamed(choice[@"effect"]);
    BOOL animate = changed && button.window && !UIAccessibilityIsReduceMotionEnabled();
    if (animate) {
        for (UIView *view = button; view; view = view.superview) {
            if (view.hidden) { animate = NO; break; }
        }
    }
    if (animate && spec && spec->kind == EffectReplace &&
        ApplyPanelSymbolReplacement(button, symbol, active, spec, choice[@"scope"],
            Number(choice[@"speed"], 1, 0.1, 10))) return;
    [button setSymbolName:symbol active:active];
    if (animate && [choice[@"trigger"] isEqual:@"stateChange"]) RunPanelIconEffect(button.glyph, choice);
}

static char MainLayoutRoleKey;
static void PlaceConfiguredButton(UIView *parent, UIButton *control, NSString *page, NSString *name, CGFloat offsetY) {
    YTPanelButton *button = (YTPanelButton *)control;
    NSDictionary *item = PanelItem(page, name);
    objc_setAssociatedObject(control,&MainLayoutRoleKey,name,OBJC_ASSOCIATION_COPY_NONATOMIC);
    CGRect frame = CGRectOffset(LayerFrame(item), 0, offsetY);
    button.frame = frame;
    button.pointSize = [item[@"pointSize"] doubleValue];
    button.weight = item[@"weight"];
    button.alternateWeight = item[@"alternateWeight"];
    button.alignment = Alignment(item, NSTextAlignmentCenter);
    button.verticalAlignment = Text(item[@"verticalAlign"],@"center");
    button.fit = [item[@"fit"] boolValue];
    button.designOpacity = Number(item[@"opacity"], 1, 0, 1);
    button.tintColor = HexColor(item[@"color"]);
    button.stateSymbols = [item[@"alternateSymbol"] length] ? @[item[@"symbol"], item[@"alternateSymbol"]] : @[item[@"symbol"]];
    button.symbolStyles = item[@"symbolColors"];
    button.symbolChoices = item[@"choices"];
    button.markBadgeStyles = item[@"markBadge"];
    [button setSymbolName:button.stateSymbols.firstObject];
    if (item[@"iconShadow"]) [button configureIconShadow:item[@"iconShadow"]];
    NSDictionary *relay = button.symbolChoices[@"forward"][@"relay"];
    if (relay) {
        [button applyRelaySettings:relay];
        [button configureTriangleRelay:[relay[@"directionSign"] integerValue]];
    }
    [parent addSubview:button];
}

static void ConfigurePanelLabel(UILabel *label, NSDictionary *item) {
    label.textColor = HexColor(item[@"color"]);
    label.font = [UIFont systemFontOfSize:[item[@"pointSize"] doubleValue] weight:TextWeight(item[@"weight"])];
    label.textAlignment = Alignment(item, NSTextAlignmentLeft);
    label.alpha = Number(item[@"opacity"], 1, 0, 1);
    if (item[@"iconShadow"]) ApplyIconShadow(label.layer, item[@"iconShadow"]);
}

static void ShowPanelSaveFeedback(UIButton *control) {
    YTPanelButton *button = (YTPanelButton *)control;
    if (![button.symbolChoices[@"forward"][@"trigger"] isEqual:@"operationCompleted"]) return;
    NSUInteger generation = ++button.feedbackGeneration;
    button.alpha = button.designOpacity;
    SetPanelButtonState(button, YES, @"片段已保存");
    __weak YTPanelButton *weakButton = button;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 850 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTPanelButton *target = weakButton;
        if (target.feedbackGeneration != generation) return;
        target.feedbackGeneration = 0;
        SetPanelButtonState(target, NO, @"保存片段");
        target.alpha = target.designOpacity * (target.enabled ? 1 : 0.32);
    });
}
