extern void YTRefreshClipShelves(void);
#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <math.h>
#import <string.h>
@interface YTClipLibraryNavigation : UIViewController
@property(nonatomic, readonly) BOOL shouldTraceLibrarySwipes;
- (void)releaseLibraryHostEdge;
- (void)setLibraryHostEdge:(UIScreenEdgePanGestureRecognizer *)gesture;
- (void)handleLibraryHostEdge:(UIScreenEdgePanGestureRecognizer *)gesture;
@end
@interface YTClipLibraryDiagnostics : NSObject
+ (void)append:(NSString *)message;
+ (NSArray<NSString *> *)snapshot;
@end
@interface YTNativeLibraryPreview : NSObject
+ (UIViewController *)makeWithSamples:(NSArray *)samples page:(NSDictionary *)page shelfPage:(NSDictionary *)shelf video:(NSString *)video opened:(void (^)(NSNumber *))opened deleted:(void (^)(NSArray *))deleted renamed:(void (^)(NSNumber *, NSDictionary *))renamed closed:(void (^)(void))closed;
@end
static NSString *const ClipStore = @"YTTimeProbe.TimeClips.v1";
static char ClipLibraryPlaybackProbeKey;
static void EditRecords(NSArray *keys, NSDictionary *changes) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *videos = [[defaults dictionaryForKey:ClipStore] mutableCopy];
    for (NSArray *key in keys) {
        NSMutableArray *clips = [videos[key[0]] mutableCopy];
        NSUInteger i = [clips indexOfObjectPassingTest:^BOOL(id item, NSUInteger index, BOOL *stop) {
            return [item isKindOfClass:NSDictionary.class] && [item[@"id"] isEqual:key[1]];
        }];
        if (!clips || i == NSNotFound) continue;
        if (changes) {
            NSMutableDictionary *clip = [clips[i] mutableCopy];
            [clip addEntriesFromDictionary:changes];
            clips[i] = clip;
        } else [clips removeObjectAtIndex:i];
        videos[key[0]] = clips;
    }
    if (videos) {
        [defaults setObject:videos forKey:ClipStore];
        YTRefreshClipShelves();
    }
}
static void PlayShelfRecord(NSArray<NSString *> *key, double seconds, UIView *source);
extern NSString *YTShelfWatchLocation(UIWindow *window, NSString *videoID);

static UIView *ClipLibraryAppView(UIView *source) {
    Class appViewClass = NSClassFromString(@"YTAppView");
    for (UIView *view = source; view; view = view.superview) {
        if (appViewClass && [view isKindOfClass:appViewClass]) return view;
    }
    return nil;
}

static UIView *ClipLibraryWatchLayer(UIView *appView) {
    Class watchLayerClass = NSClassFromString(@"YTWatchLayerView");
    for (UIView *child in appView.subviews) {
        if (watchLayerClass && [child isKindOfClass:watchLayerClass]) return child;
    }
    return nil;
}

static NSString *ClipLibraryViewChain(UIView *view, UIView *stop) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (UIView *node = view; node && names.count < 16; node = node.superview) {
        [names addObject:NSStringFromClass(node.class)];
        if (node == stop) break;
    }
    return [names componentsJoinedByString:@" > "];
}

@interface YTClipLibrarySwipeProbe : UIGestureRecognizer
@property(nonatomic, weak) YTClipLibraryNavigation *library;
@property(nonatomic, weak) UITouch *sample;
@property(nonatomic) CGPoint startPoint;
@property(nonatomic) BOOL reportedMotion;
@end

@implementation YTClipLibrarySwipeProbe
- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other { return NO; }

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.library.shouldTraceLibrarySwipes || self.sample || touches.count != 1) {
        self.state = UIGestureRecognizerStateFailed;
        return;
    }
    self.sample = touches.anyObject;
    self.startPoint = [self.sample locationInView:self.view];
}

- (void)reportTouch:(UITouch *)touch phase:(NSString *)phase {
    CGPoint location = [touch locationInView:self.view];
    CGFloat dx = location.x - self.startPoint.x, dy = location.y - self.startPoint.y;
    BOOL rtl = self.library.viewIfLoaded.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGFloat leading = rtl ? CGRectGetMaxX(self.view.bounds) - self.startPoint.x : self.startPoint.x - CGRectGetMinX(self.view.bounds);
    CGFloat forward = rtl ? -dx : dx;
    if (!self.reportedMotion && (forward < 10 || forward < fabs(dy))) return;
    self.reportedMotion = YES;
    UIView *target = touch.view;
    UIView *page = self.library.viewIfLoaded;
    NSMutableArray<NSString *> *gestures = [NSMutableArray array];
    for (UIView *node = target; node && gestures.count < 18; node = node.superview) {
        for (UIGestureRecognizer *recognizer in node.gestureRecognizers) {
            if (recognizer != self &&
                ([recognizer isKindOfClass:UIPanGestureRecognizer.class] ||
                 [recognizer isKindOfClass:UISwipeGestureRecognizer.class]) &&
                (node == page || recognizer.state != UIGestureRecognizerStatePossible)) {
                [gestures addObject:[NSString stringWithFormat:@"%@/%@=%ld",
                    NSStringFromClass(node.class), NSStringFromClass(recognizer.class), (long)recognizer.state]];
            }
        }
    }
    [YTClipLibraryDiagnostics append:[NSString stringWithFormat:
        @"window swipe %@ leading=%.1f dx=%.1f dy=%.1f inLibrary=%d hit=[%@] gestures=[%@]",
        phase, leading, dx, dy, page && (target == page || [target isDescendantOfView:page]),
        ClipLibraryViewChain(target, self.view), [gestures componentsJoinedByString:@", "]]];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.reportedMotion && self.sample && [touches containsObject:self.sample]) [self reportTouch:self.sample phase:@"moving"];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.sample && [touches containsObject:self.sample]) [self reportTouch:self.sample phase:@"ended"];
    self.state = UIGestureRecognizerStateFailed;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.sample && [touches containsObject:self.sample]) [self reportTouch:self.sample phase:@"cancelled"];
    self.state = UIGestureRecognizerStateFailed;
}

- (void)reset {
    [super reset];
    self.sample = nil;
    self.reportedMotion = NO;
}
@end

@interface YTClipLibraryContext : UIViewController
@property(nonatomic, strong) UIView *layerView;
@property(nonatomic, strong) YTClipLibrarySwipeProbe *swipeProbe;
@property(nonatomic, copy) NSString *lastTabLayers;
@property(nonatomic, weak) UIView *reorderedTabBar;
@property(nonatomic, weak) UIView *originalTabBehind;
@property(nonatomic, weak) UIView *originalTabInFront;
@property(nonatomic, strong) NSTimer *layeringTimer;
@property(nonatomic, weak) UIScreenEdgePanGestureRecognizer *observedHostEdge;
@property(nonatomic, copy) NSString *hostBeforeEdge;
- (void)observeHostClipLibraryEdge:(UIScreenEdgePanGestureRecognizer *)gesture;
@end

static NSString *ClipLibraryHostEdgeActions(UIGestureRecognizer *gesture) {
    Ivar targetsIvar = class_getInstanceVariable(gesture.class, "_targets");
    if (!targetsIvar || ivar_getTypeEncoding(targetsIvar)[0] != '@') return @"unavailable";
    id targets = object_getIvar(gesture, targetsIvar);
    if (![targets isKindOfClass:NSArray.class]) return @"unavailable";
    NSMutableArray<NSString *> *actions = [NSMutableArray array];
    for (id item in (NSArray *)targets) {
        Ivar actionIvar = class_getInstanceVariable([item class], "_action");
        if (!actionIvar || ivar_getTypeEncoding(actionIvar)[0] != ':') continue;
        const char *bytes = (const char *)(__bridge const void *)item;
        SEL action = NULL;
        memcpy(&action, bytes + ivar_getOffset(actionIvar), sizeof(action));
        if (action) [actions addObject:NSStringFromSelector(action)];
    }
    return actions.count ? [actions componentsJoinedByString:@","] : @"unavailable";
}

static NSString *ClipLibraryHostNavigationState(UIViewController *owner, NSUInteger depth) {
    if (!owner || depth >= 5) return @"";
    NSMutableArray<NSString *> *states = [NSMutableArray array];
    NSString *name = NSStringFromClass(owner.class);
    if ([owner isKindOfClass:UINavigationController.class]) {
        UINavigationController *navigation = (UINavigationController *)owner;
        name = [NSString stringWithFormat:@"%@(%lu:%@)", name, (unsigned long)navigation.viewControllers.count,
                NSStringFromClass(navigation.topViewController.class)];
    }
    [states addObject:name];
    for (UIViewController *child in owner.childViewControllers) {
        if (child.viewIfLoaded.window && !child.viewIfLoaded.hidden &&
            ![child isKindOfClass:YTClipLibraryContext.class]) {
            [states addObject:ClipLibraryHostNavigationState(child, depth + 1)];
        }
    }
    return [states componentsJoinedByString:@">"];
}

@implementation YTClipLibraryContext
- (void)loadView {
    UIView *view = [UIView new];
    view.backgroundColor = UIColor.clearColor;
    self.view = view;
}

- (void)observeHostClipLibraryEdge:(UIScreenEdgePanGestureRecognizer *)gesture {
    YTClipLibraryNavigation *library = (id)self.presentedViewController;
    if ([library isKindOfClass:YTClipLibraryNavigation.class]) [library handleLibraryHostEdge:gesture];
    if (gesture.state == UIGestureRecognizerStateBegan) {
        YTClipLibraryNavigation *page = (id)self.presentedViewController;
        if (![page isKindOfClass:YTClipLibraryNavigation.class] || !page.shouldTraceLibrarySwipes) return;
        self.hostBeforeEdge = ClipLibraryHostNavigationState(self.parentViewController, 0);
        [YTClipLibraryDiagnostics append:[@"native edge began host=" stringByAppendingString:self.hostBeforeEdge]];
        return;
    }
    if (!self.hostBeforeEdge || (gesture.state != UIGestureRecognizerStateEnded &&
        gesture.state != UIGestureRecognizerStateCancelled && gesture.state != UIGestureRecognizerStateFailed)) return;

    NSString *before = self.hostBeforeEdge;
    self.hostBeforeEdge = nil;
    CGPoint distance = [gesture translationInView:gesture.view];
    [YTClipLibraryDiagnostics append:[NSString stringWithFormat:@"native edge ended state=%ld dx=%.1f",
        (long)gesture.state, distance.x]];
    __weak UIViewController *owner = self.parentViewController;
    __weak YTClipLibraryContext *context = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 700 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        NSString *after = ClipLibraryHostNavigationState(owner, 0);
        [YTClipLibraryDiagnostics append:[NSString stringWithFormat:@"native edge outcome changed=%d library=%d host=%@",
            ![before isEqualToString:after], context.presentedViewController != nil, after]];
    });
}
@end

static void DescribeClipLibraryTabs(UIView *view, UIView *appView, UIView *branch, UIView *libraryLayer,
                                    NSUInteger branchIndex, NSMutableArray<NSString *> *tabs) {
    if (view == libraryLayer || tabs.count >= 8) return;
    NSString *name = NSStringFromClass(view.class);
    if ([view isKindOfClass:UITabBar.class] || [name isEqualToString:@"YTFloatingPivotBarView"]) {
        [tabs addObject:[NSString stringWithFormat:@"branch=%@[%lu] hidden=%d alpha=%.2f interaction=%d path=[%@]",
            NSStringFromClass(branch.class), (unsigned long)branchIndex, view.hidden, view.alpha,
            view.userInteractionEnabled, ClipLibraryViewChain(view, appView)]];
    }
    for (UIView *child in view.subviews) DescribeClipLibraryTabs(child, appView, branch, libraryLayer, branchIndex, tabs);
}

static void RecordClipLibraryTabLayers(YTClipLibraryContext *context, NSString *phase) {
    UIView *layer = context.layerView;
    UIView *appView = layer.superview;
    if (!appView) return;
    UIView *watch = ClipLibraryWatchLayer(appView);
    NSArray<UIView *> *branches = appView.subviews;
    NSMutableArray<NSString *> *tabs = [NSMutableArray array];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    [branches enumerateObjectsUsingBlock:^(UIView *branch, NSUInteger index, BOOL *stop) {
        [order addObject:branch == layer ? @"CLIP_LIBRARY" : NSStringFromClass(branch.class)];
        DescribeClipLibraryTabs(branch, appView, branch, layer, index, tabs);
    }];
    NSString *status = [NSString stringWithFormat:@"library=%lu watch=%@ appOrderBackToFront=[%@] tabs={%@}",
        (unsigned long)[branches indexOfObjectIdenticalTo:layer],
        watch ? @([branches indexOfObjectIdenticalTo:watch]).stringValue : @"absent",
        [order componentsJoinedByString:@", "], tabs.count ? [tabs componentsJoinedByString:@" ; "] : @"none"];
    if (![status isEqualToString:context.lastTabLayers]) {
        context.lastTabLayers = status;
        [YTClipLibraryDiagnostics append:[NSString stringWithFormat:@"library tab layers phase=%@ %@", phase, status]];
    }
}

static void RemoveClipLibraryContext(YTClipLibraryContext *context) {
    [context.swipeProbe.library releaseLibraryHostEdge];
    [context.layeringTimer invalidate];
    context.layeringTimer = nil;
    [context.observedHostEdge removeTarget:context action:@selector(observeHostClipLibraryEdge:)];
    [context.swipeProbe.view removeGestureRecognizer:context.swipeProbe];
    UIView *appView = context.layerView.superview;
    UIView *tab = context.reorderedTabBar;
    if (appView && tab.superview == appView) {
        if (context.originalTabInFront.superview == appView) {
            [appView insertSubview:tab belowSubview:context.originalTabInFront];
        } else if (context.originalTabBehind.superview == appView) {
            [appView insertSubview:tab aboveSubview:context.originalTabBehind];
        }
        [YTClipLibraryDiagnostics append:@"clip library ended temporary tab ordering"];
    }
    [context willMoveToParentViewController:nil];
    [context.viewIfLoaded removeFromSuperview];
    [context.layerView removeFromSuperview];
    [context removeFromParentViewController];
}

static void RefreshClipLibraryLayering(YTClipLibraryContext *context) {
    UIView *host = context.layerView;
    UIView *appView = host.superview;
    if (!appView) return;
    UIView *watch = ClipLibraryWatchLayer(appView);
    if (watch && [appView.subviews indexOfObjectIdenticalTo:host] > [appView.subviews indexOfObjectIdenticalTo:watch]) {
        [appView insertSubview:host belowSubview:watch];
        [YTClipLibraryDiagnostics append:@"clip library context moved below watch layer"];
    }
    NSArray<UIView *> *layers = appView.subviews;
    Class tabBarClass = NSClassFromString(@"YTFloatingPivotBarView");
    UIView *tab = nil;
    for (UIView *layer in layers) {
        if (tabBarClass && [layer isKindOfClass:tabBarClass]) { tab = layer; break; }
    }
    if (!tab) return;
    NSUInteger tabIndex = [layers indexOfObjectIdenticalTo:tab];
    NSUInteger hostIndex = [layers indexOfObjectIdenticalTo:host];
    if (tabIndex <= hostIndex) return;
    NSUInteger watchIndex = watch ? [layers indexOfObjectIdenticalTo:watch] : NSNotFound;
    if (tabIndex < watchIndex) {
        [appView insertSubview:host aboveSubview:tab];
        [YTClipLibraryDiagnostics append:@"clip library moved above native tab bar"];
        return;
    }
    if (context.reorderedTabBar != tab) {
        context.reorderedTabBar = tab;
        context.originalTabBehind = tabIndex > 0 && layers[tabIndex - 1] != host ? layers[tabIndex - 1] : nil;
        context.originalTabInFront = tabIndex + 1 < layers.count && layers[tabIndex + 1] != host ? layers[tabIndex + 1] : nil;
    }
    [appView insertSubview:tab belowSubview:host];
    [YTClipLibraryDiagnostics append:@"clip library reordered native tab bar below library"];
}

static void RefreshClipLibraryHostEdge(YTClipLibraryContext *context, UIView *appView) {
    UIScreenEdgePanGestureRecognizer *edge = nil;
    UIRectEdge leading = appView.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft
        ? UIRectEdgeRight : UIRectEdgeLeft;
    for (UIGestureRecognizer *recognizer in appView.gestureRecognizers) {
        if ([recognizer isKindOfClass:UIScreenEdgePanGestureRecognizer.class] &&
            (((UIScreenEdgePanGestureRecognizer *)recognizer).edges & leading)) {
            edge = (UIScreenEdgePanGestureRecognizer *)recognizer;
            break;
        }
    }
    if (edge == context.observedHostEdge) return;
    [context.observedHostEdge removeTarget:context action:@selector(observeHostClipLibraryEdge:)];
    context.hostBeforeEdge = nil;
    context.observedHostEdge = edge;
    YTClipLibraryNavigation *library = (id)context.presentedViewController;
    if ([library isKindOfClass:YTClipLibraryNavigation.class]) [library setLibraryHostEdge:edge];
    if (!edge) return;
    [YTClipLibraryDiagnostics append:[NSString stringWithFormat:@"native edge target actions=[%@]", ClipLibraryHostEdgeActions(edge)]];
    [edge addTarget:context action:@selector(observeHostClipLibraryEdge:)];
}

static YTClipLibraryContext *AttachClipLibrary(UIViewController *source, YTClipLibraryNavigation *library) {
    UIView *appView = ClipLibraryAppView(source.viewIfLoaded);
    UIResponder *owner = appView.nextResponder;
    while (owner && ![owner isKindOfClass:UIViewController.class]) owner = owner.nextResponder;
    if (!appView.window || !owner) return nil;
    for (UIView *child in appView.subviews) {
        if ([child.accessibilityIdentifier isEqualToString:@"YTFrameStep.ClipLibraryContext"]) return nil;
    }

    UIViewController *container = (UIViewController *)owner;
    YTClipLibraryContext *context = [YTClipLibraryContext new];
    context.definesPresentationContext = YES;
    [container addChildViewController:context];
    UIView *layer = [[UIView alloc] initWithFrame:appView.bounds];
    layer.accessibilityIdentifier = @"YTFrameStep.ClipLibraryContext";
    layer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    context.layerView = layer;
    UIView *contextView = context.view;
    contextView.frame = layer.bounds;
    contextView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [layer addSubview:contextView];
    UIView *watch = ClipLibraryWatchLayer(appView);
    if (watch) [appView insertSubview:layer belowSubview:watch];
    else [appView addSubview:layer];
    [context didMoveToParentViewController:container];

    RefreshClipLibraryLayering(context);
    [YTClipLibraryDiagnostics append:[NSString stringWithFormat:
        @"clip library local modal requested host=%@ watchLayer=%d", NSStringFromClass(container.class), watch != nil]];
    RecordClipLibraryTabLayers(context, @"presenting");
    [context presentViewController:library animated:YES completion:^{
        RecordClipLibraryTabLayers(context, @"presented");
        RefreshClipLibraryLayering(context);
        [YTClipLibraryDiagnostics append:[NSString stringWithFormat:
            @"clip library local modal shown local=%d presenter=%@",
            [library.view isDescendantOfView:layer], NSStringFromClass(library.presentingViewController.class)]];
    }];
    if (!library.presentingViewController && !context.presentedViewController) {
        RemoveClipLibraryContext(context);
        return nil;
    }
    YTClipLibrarySwipeProbe *probe = [[YTClipLibrarySwipeProbe alloc] initWithTarget:nil action:NULL];
    probe.library = library;
    probe.cancelsTouchesInView = NO;
    probe.delaysTouchesBegan = NO;
    probe.delaysTouchesEnded = NO;
    context.swipeProbe = probe;
    [appView.window addGestureRecognizer:probe];
    RefreshClipLibraryHostEdge(context, appView);
    __weak YTClipLibraryContext *weakContext = context;
    context.layeringTimer = [NSTimer timerWithTimeInterval:0.06 repeats:YES block:^(NSTimer *tick) {
        YTClipLibraryContext *scope = weakContext;
        UIView *currentAppView = scope.layerView.superview;
        if (!currentAppView.window) { [tick invalidate]; return; }
        RefreshClipLibraryLayering(scope);
        RefreshClipLibraryHostEdge(scope, currentAppView);
    }];
    [NSRunLoop.mainRunLoop addTimer:context.layeringTimer forMode:NSRunLoopCommonModes];
    return context;
}

static void RecordClipLibraryExitState(NSString *phase, UIViewController *host, YTClipLibraryNavigation *library) {
    UIView *source = host.viewIfLoaded;
    UIWindow *window = source.window;
    CALayer *presentation = source.layer.presentationLayer;
    CGPoint center = CGPointMake(CGRectGetMidX(window.bounds), CGRectGetMidY(window.bounds));
    UIView *hit = [window hitTest:center withEvent:nil];
    UIView *libraryView = library.viewIfLoaded;
    BOOL touchesLibrary = libraryView && (hit == libraryView || [hit isDescendantOfView:libraryView]);
    BOOL touchesSource = source && (hit == source || [hit isDescendantOfView:source]);
    [YTClipLibraryDiagnostics append:[NSString stringWithFormat:
        @"%@ libraryAttached=%d libraryInWindow=%d sourceInWindow=%d sourceHidden=%d sourceInteraction=%d "
        @"sourceAlpha=%.2f sourcePresentationOpacity=%.2f sourceTintMode=%ld windowInteraction=%d sourcePresenting=%d "
        @"keyWindow=%d centerHit=%@ hitLibrary=%d hitSource=%d",
        phase, library.presentingViewController != nil, library.viewIfLoaded.window != nil, window != nil,
        source.hidden, source.userInteractionEnabled, source.alpha, presentation ? presentation.opacity : source.layer.opacity,
        (long)source.tintAdjustmentMode, window.userInteractionEnabled, host.presentedViewController != nil,
        window.isKeyWindow, hit ? NSStringFromClass(hit.class) : @"none", touchesLibrary, touchesSource]];
}

static void ReportClipLibraryReturn(YTClipLibraryNavigation *library, UIViewController *host) {
    __weak UIViewController *weakHost = host;
    __weak YTClipLibraryNavigation *weakLibrary = library;
    dispatch_async(dispatch_get_main_queue(), ^{
        RecordClipLibraryExitState(@"return to You after dismissal", weakHost, weakLibrary);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        RecordClipLibraryExitState(@"return to You after 250 ms", weakHost, weakLibrary);
    });
}

static BOOL RecordShelfWatchLocation(UIWindow *window, NSString *videoID, YTClipLibraryNavigation *library,
                                     YTClipLibraryContext *context, NSString *__strong *previous) {
    NSString *location = YTShelfWatchLocation(window, videoID);
    UIView *page = library.viewIfLoaded;
    UIView *host = context.layerView;
    UIView *appView = host.superview;
    UIView *watch = ClipLibraryWatchLayer(appView);
    BOOL local = page && host && [page isDescendantOfView:host];
    BOOL underWatch = local && watch &&
        [appView.subviews indexOfObjectIdenticalTo:host] < [appView.subviews indexOfObjectIdenticalTo:watch];
    NSString *status = [NSString stringWithFormat:
        @"%@ libraryMounted=%d libraryInWindow=%d local=%d watchLayer=%d belowWatch=%d",
        location ?: @"player absent", library.presentingViewController != nil, page.window != nil, local, watch != nil,
        underWatch];
    RecordClipLibraryTabLayers(context, @"video");
    if (![status isEqualToString:*previous]) {
        [YTClipLibraryDiagnostics append:[@"clip jump " stringByAppendingString:status]];
        CGPoint bottom = CGPointMake(CGRectGetMidX(window.bounds), CGRectGetMaxY(window.bounds) -
            window.safeAreaInsets.bottom - 24);
        UIView *hit = [window hitTest:bottom withEvent:nil];
        [YTClipLibraryDiagnostics append:[NSString stringWithFormat:@"clip jump bottom hit=%@ inLibrary=%d",
            hit ? NSStringFromClass(hit.class) : @"none", page && (hit == page || [hit isDescendantOfView:page])]];
        *previous = status;
    }
    return location != nil;
}

static void PlayFromLibrary(UIViewController *host, YTClipLibraryNavigation *library, YTClipLibraryContext *context,
                            NSArray<NSString *> *key, double target) {
    UIWindow *window = library.viewIfLoaded.window;
    if (!window || !context || !library.presentingViewController || host.viewIfLoaded.window != window) return;
    [objc_getAssociatedObject(library, &ClipLibraryPlaybackProbeKey) invalidate];

    __weak UIWindow *weakWindow = window;
    __weak YTClipLibraryNavigation *weakLibrary = library;
    __weak YTClipLibraryContext *weakContext = context;
    __block NSString *lastLocation = nil;
    __block BOOL sawVideo = NO;
    __block NSUInteger absentChecks = 0;
    NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
    RefreshClipLibraryLayering(context);
    RecordShelfWatchLocation(window, key.firstObject, library, context, &lastLocation);
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.24 repeats:YES block:^(NSTimer *tick) {
        YTClipLibraryNavigation *page = weakLibrary;
        YTClipLibraryContext *scope = weakContext;
        UIWindow *sceneWindow = weakWindow;
        if (!sceneWindow || !scope || page.viewIfLoaded.window != sceneWindow) { [tick invalidate]; return; }
        RefreshClipLibraryLayering(scope);
        if (RecordShelfWatchLocation(sceneWindow, key.firstObject, page, scope, &lastLocation)) {
            sawVideo = YES;
            absentChecks = 0;
        } else if ((sawVideo && ++absentChecks >= 3) ||
                   (!sawVideo && NSProcessInfo.processInfo.systemUptime - started >= 8)) {
            [tick invalidate];
        }
    }];
    objc_setAssociatedObject(library, &ClipLibraryPlaybackProbeKey, timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    [YTClipLibraryDiagnostics append:@"clip jump player command requested"];
    PlayShelfRecord(key, target, host.view);
    [YTClipLibraryDiagnostics append:@"clip jump player command returned"];
}

static void OpenClips(UIViewController *host) {
    if (!host || !host.view.window || host.presentedViewController) return;
    NSDictionary *videos = [NSUserDefaults.standardUserDefaults dictionaryForKey:ClipStore];
    NSMutableArray *rows = [NSMutableArray array], *keys = [NSMutableArray array];
    for (NSString *video in [videos.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if (![videos[video] isKindOfClass:NSArray.class]) continue;
        for (NSDictionary *record in videos[video]) {
            if (![record isKindOfClass:NSDictionary.class] || ![record[@"id"] isKindOfClass:NSString.class]) continue;
            NSMutableDictionary *row = [record mutableCopy];
            NSDictionary *metadata = [[NSUserDefaults.standardUserDefaults dictionaryForKey:@"YTTimeProbe.VideoInfo.v1"] objectForKey:video];
            row[@"videoID"] = video;
            row[@"video"] = record[@"video"] ?: metadata[@"title"] ?: @"视频标题待载入";
            row[@"author"] = metadata[@"author"];
            NSNumber *duration = metadata[@"duration"];
            if ([duration isKindOfClass:NSNumber.class] && duration.integerValue > 0 && duration.integerValue <= 864000) {
                NSInteger whole = duration.integerValue;
                row[@"videoDuration"] = whole >= 3600
                    ? [NSString stringWithFormat:@"%ld:%02ld:%02ld",(long)(whole/3600),(long)(whole/60%60),(long)(whole%60)]
                    : [NSString stringWithFormat:@"%ld:%02ld",(long)(whole/60),(long)(whole%60)];
            }
            NSString *valid = [video stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"]];
            NSString *poster = [metadata[@"poster"] isKindOfClass:NSString.class] ? metadata[@"poster"] : nil;
            if (!valid.length && video.length == 11) {
                NSString *standard = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg",video];
                NSString *variant = [NSURL URLWithString:poster ?: @""].lastPathComponent.stringByDeletingPathExtension;
                if (!poster.length || [variant isEqualToString:@"mqdefault"] || [variant isEqualToString:@"default"]) {
                    row[@"posterFallback"] = poster.length ? poster : standard;
                    poster = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg",video];
                }
            }
            row[@"poster"] = poster;
            NSInteger seconds = MAX(0, (NSInteger)[record[@"start"] doubleValue]);
            row[@"time"] = [NSString stringWithFormat:@"%ld:%02ld",(long)(seconds/60),(long)(seconds%60)];
            NSData *cover = record[@"cover"];
            if ([cover isKindOfClass:NSData.class]) row[@"photo"] = [UIImage imageWithData:cover];
            [rows addObject:row];
            [keys addObject:@[video,record[@"id"]]];
        }
    }
    __weak UIViewController *weakHost = host;
    __block __weak YTClipLibraryNavigation *weakPage = nil;
    __block __weak YTClipLibraryContext *weakContext = nil;
    YTClipLibraryNavigation *page = (id)[YTNativeLibraryPreview makeWithSamples:rows page:@{} shelfPage:@{} video:nil opened:^(NSNumber *n) {
        NSUInteger index = n.unsignedIntegerValue;
        if (index >= keys.count) return;
        PlayFromLibrary(weakHost, weakPage, weakContext, keys[index], [rows[index][@"start"] doubleValue]);
    } deleted:^(NSArray *indices) {
        NSMutableArray *selected = [NSMutableArray array];
        for (NSNumber *n in indices) [selected addObject:keys[n.unsignedIntegerValue]];
        EditRecords(selected,nil);
    } renamed:^(NSNumber *n, NSDictionary *fields) {
        EditRecords(@[keys[n.unsignedIntegerValue]],fields);
    } closed:^{
        YTClipLibraryContext *context = weakContext;
        if (context) RemoveClipLibraryContext(context);
        ReportClipLibraryReturn(weakPage, weakHost);
    }];
    if (!page) return;
    weakPage = page;
    YTClipLibraryContext *context = AttachClipLibrary(host, page);
    weakContext = context;
    if (!context) [YTClipLibraryDiagnostics append:@"clip library could not attach local presentation context"];
}
