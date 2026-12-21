static char NativeTransportProbeKey, NativeTransportControlKey, NativeTransportScanKey;
static NSMutableArray<NSString *> *NativeTransportProbeLines;
static void UpdatePanelFromNativeControl(UIViewController *player, UIControl *control, int state);
static void NativeTransportLabelChanged(UIControl *control, NSString *label);
static NSMutableArray<NSString *> *NativeTransportCandidates;

static int PlaybackStateFromActionLabel(NSString *label) {
    NSString *value = label.lowercaseString ?: @"";
    if ([@[@"pause",@"暂停",@"暫停",@"一時停止"] containsObject:value]) return 1;
    if ([@[@"play",@"播放",@"再生",@"继续播放",@"繼續播放",@"resume"] containsObject:value]) return 0;
    return -1;
}

static int NativePlaybackState(UIControl *control) {
    return PlaybackStateFromActionLabel(control.accessibilityLabel);
}
static void NativeProbeAdd(NSString *message) {
    if (!NSThread.isMainThread) return;
    if (!NativeTransportProbeLines) NativeTransportProbeLines = [NSMutableArray array];
    if (NativeTransportProbeLines.count >= 360) [NativeTransportProbeLines removeObjectAtIndex:0];
    [NativeTransportProbeLines addObject:[NSString stringWithFormat:@"%.3f %@",CACurrentMediaTime(),message]];
}
static NSString *NativeTransportReport(void) {
    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithObject:@"YTFrameStep 0.3.2 · transport events"];
    if (NativeTransportCandidates) [lines addObjectsFromArray:NativeTransportCandidates];
    if (NativeTransportProbeLines) [lines addObjectsFromArray:NativeTransportProbeLines];
    return [lines componentsJoinedByString:@"\n"];
}

static void ReplaceMethod(Class cls, SEL selector, Method method, IMP hook);
static char TransportObservedReceiverKey;

static void RecordPlaybackCallback(id owner, SEL selector, NSString *value) {
    if (![objc_getAssociatedObject(owner, &TransportObservedReceiverKey) anyObject]) return;
    NSString *line = [NSString stringWithFormat:@"playback callback %@.%@ value=%@",
        NSStringFromClass([owner class]), NSStringFromSelector(selector), value ?: @"-"];
    if (NSThread.isMainThread) NativeProbeAdd(line);
    else dispatch_async(dispatch_get_main_queue(), ^{ NativeProbeAdd(line); });
}

static void ProbePlaybackCallbacks(id owner, UIControl *control) {
    if (!owner || owner == NSNull.null) return;
    NSString *ownerClass = NSStringFromClass(object_getClass(owner));
    if (![ownerClass hasPrefix:@"YT"] && ![ownerClass hasPrefix:@"ML"]) return;
    NSHashTable *binding = [NSHashTable weakObjectsHashTable];
    [binding addObject:control];
    objc_setAssociatedObject(owner, &TransportObservedReceiverKey, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    static NSMutableSet *examined;
    if (!examined) examined = [NSMutableSet set];
    Class cls = object_getClass(owner);
    if ([examined containsObject:cls]) return;
    [examined addObject:cls];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSUInteger installed = 0;
    for (Class candidateClass = cls; candidateClass && candidateClass != UIViewController.class && candidateClass != NSObject.class;
         candidateClass = class_getSuperclass(candidateClass)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(candidateClass, &count);
        for (unsigned int i = 0; i < count; i++) {
            Method method = methods[i];
            SEL selector = method_getName(method);
            NSString *label = NSStringFromSelector(selector);
            NSString *name = label.lowercaseString;
            BOOL refersToPlayback = [name containsString:@"playbackstate"] || [name containsString:@"playerstate"] ||
                [name containsString:@"playbackstatus"] || [name containsString:@"timecontrolstatus"] ||
                [name containsString:@"playbackrate"] || [name containsString:@"ratechanged"];
            BOOL change = [name containsString:@"change"] || [name containsString:@"update"] || [name hasPrefix:@"set"];
            BOOL lifecycle = [name containsString:@"playbackdidstart"] || [name containsString:@"playbackdidpause"] ||
                [name containsString:@"playbackdidresume"] || [name containsString:@"playbackdidend"] ||
                [name containsString:@"playbackdidstop"] || [name containsString:@"playerdidpause"];
            if (!(refersToPlayback && change) && !lifecycle) continue;
            if ([candidates containsObject:label]) continue;
            [candidates addObject:label];
            char result[16] = {}, argument[16] = {};
            method_getReturnType(method, result, sizeof(result));
            if (result[0] != 'v' || installed >= 8) continue;
            unsigned int arity = method_getNumberOfArguments(method);
            Method actual = class_getInstanceMethod(cls, selector);
            if (actual != method) continue;
            IMP original = method_getImplementation(method), hook = NULL;
            if (arity == 2) {
                hook = imp_implementationWithBlock(^(id receiver) {
                    ((void (*)(id, SEL))original)(receiver, selector);
                    RecordPlaybackCallback(receiver, selector, nil);
                });
            } else if (arity == 3) {
                method_getArgumentType(method, 2, argument, sizeof(argument));
                if (argument[0] == '@' && argument[1] != '?') {
                    hook = imp_implementationWithBlock(^(id receiver, id value) {
                        ((void (*)(id, SEL, id))original)(receiver, selector, value);
                        RecordPlaybackCallback(receiver, selector, value ? NSStringFromClass([value class]) : nil);
                    });
                } else if (argument[0] == 'q' || argument[0] == 'Q') {
                    hook = imp_implementationWithBlock(^(id receiver, int64_t value) {
                        ((void (*)(id, SEL, int64_t))original)(receiver, selector, value);
                        RecordPlaybackCallback(receiver, selector, [NSString stringWithFormat:@"%lld", (long long)value]);
                    });
                } else if (argument[0] == 'i' || argument[0] == 'I') {
                    hook = imp_implementationWithBlock(^(id receiver, int value) {
                        ((void (*)(id, SEL, int))original)(receiver, selector, value);
                        RecordPlaybackCallback(receiver, selector, [NSString stringWithFormat:@"%d", value]);
                    });
                } else if (argument[0] == 'B') {
                    hook = imp_implementationWithBlock(^(id receiver, BOOL value) {
                        ((void (*)(id, SEL, BOOL))original)(receiver, selector, value);
                        RecordPlaybackCallback(receiver, selector, value ? @"true" : @"false");
                    });
                } else if (argument[0] == 'd') {
                    hook = imp_implementationWithBlock(^(id receiver, double value) {
                        ((void (*)(id, SEL, double))original)(receiver, selector, value);
                        RecordPlaybackCallback(receiver, selector, [NSString stringWithFormat:@"%.3f", value]);
                    });
                } else if (argument[0] == 'f') {
                    hook = imp_implementationWithBlock(^(id receiver, float value) {
                        ((void (*)(id, SEL, float))original)(receiver, selector, value);
                        RecordPlaybackCallback(receiver, selector, [NSString stringWithFormat:@"%.3f", (double)value]);
                    });
                }
            } else if (arity == 4) {
                char first[16] = {}, second[16] = {};
                method_getArgumentType(method, 2, first, sizeof(first));
                method_getArgumentType(method, 3, second, sizeof(second));
                if (first[0] == '@' && first[1] != '?') {
                    if (second[0] == 'q' || second[0] == 'Q') {
                        hook = imp_implementationWithBlock(^(id receiver, id sender, int64_t value) {
                            ((void (*)(id, SEL, id, int64_t))original)(receiver, selector, sender, value);
                            RecordPlaybackCallback(receiver, selector, [NSString stringWithFormat:@"%lld", (long long)value]);
                        });
                    } else if (second[0] == 'i' || second[0] == 'I') {
                        hook = imp_implementationWithBlock(^(id receiver, id sender, int value) {
                            ((void (*)(id, SEL, id, int))original)(receiver, selector, sender, value);
                            RecordPlaybackCallback(receiver, selector, [NSString stringWithFormat:@"%d", value]);
                        });
                    }
                }
            }
            if (hook) { ReplaceMethod(cls, selector, method, hook); installed++; }
        }
        free(methods);
    }
    if (!NativeTransportCandidates) NativeTransportCandidates = [NSMutableArray array];
    [NativeTransportCandidates addObject:[NSString stringWithFormat:@"callback candidates %@ installed=%lu %@", NSStringFromClass(cls),
        (unsigned long)installed, [candidates componentsJoinedByString:@","]]];
}

static void InstallNativeButtonEventProbe(void) {
    Class cls = NSClassFromString(@"YTPlaybackButton");
    SEL selector = @selector(setAccessibilityLabel:);
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method) return;
    IMP original = method_getImplementation(method);
    IMP observe = imp_implementationWithBlock(^(UIControl *button, NSString *label) {
        ((void (*)(id, SEL, NSString *))original)(button, selector, label);
        NativeTransportLabelChanged(button, label);
    });
    ReplaceMethod(cls, selector, method, observe);
}

static UIControl *NativeControlForPlayer(id controller) {
    if (!controller) return nil;
    NSHashTable *binding = objc_getAssociatedObject(controller,&NativeTransportControlKey);
    UIControl *control = binding.anyObject;
    return control.window ? control : nil;
}

@interface YTNativeTransportProbe : NSObject
@property(nonatomic,weak) UIViewController *player;
@property(nonatomic,weak) id video;
@property(nonatomic) int lastEventState;
@end

@implementation YTNativeTransportProbe
- (void)down:(UIControl *)control {
    NSMutableArray<NSString *> *actions = [NSMutableArray array];
    for (id target in control.allTargets) {
        if (target == self || target == NSNull.null) continue;
        for (NSNumber *event in @[@(UIControlEventTouchUpInside),@(UIControlEventPrimaryActionTriggered)]) {
            for (NSString *selector in [control actionsForTarget:target forControlEvent:event.unsignedIntegerValue] ?: @[])
                [actions addObject:[NSString stringWithFormat:@"%@.%@",NSStringFromClass([target class]),selector]];
        }
    }
    NativeProbeAdd([NSString stringWithFormat:@"native touch targets=%@",[actions componentsJoinedByString:@","]]);
}
@end

static void NativeTransportLabelChanged(UIControl *control, NSString *label) {
    YTNativeTransportProbe *probe = objc_getAssociatedObject(control, &NativeTransportProbeKey);
    if (!probe) return;
    int state = PlaybackStateFromActionLabel(label);
    __weak UIControl *weakControl = control;
    __weak UIViewController *weakPlayer = probe.player;
    __weak id weakVideo = probe.video;
    void (^deliver)(void) = ^{
        UIControl *button = weakControl;
        UIViewController *player = weakPlayer;
        if (!button || !player || probe.player != player || probe.video != weakVideo ||
            ReadObject(player, @"activeVideo") != weakVideo || NativeControlForPlayer(player) != button) return;
        if (state < 0) { NativeProbeAdd(@"native button change event ignored unknown action"); return; }
        if (probe.lastEventState == state) return;
        probe.lastEventState = state;
        NativeProbeAdd([NSString stringWithFormat:@"native button change event delivered state=%d", state]);
        UpdatePanelFromNativeControl(player, button, state);
    };
    if (NSThread.isMainThread) deliver();
    else dispatch_async(dispatch_get_main_queue(), deliver);
}

static UIControl *NativeTransportCandidate(UIView *controls, id player) {
    UIView *playerView = PlayerView(controls);
    for (UIView *view = controls; view; view = view.superview) {
        for (NSString *key in @[@"playPauseButton",@"_playPauseButton"]) {
            id candidate = ReadObject(view,key);
            if ([candidate isKindOfClass:UIControl.class]) return candidate;
        }
        if (view == playerView) break;
    }
    NSMutableArray<UIView *> *views = [NSMutableArray arrayWithObject:controls];
    NSUInteger budget = 170;
    while (views.count && budget--) {
        UIView *view = views.lastObject;
        [views removeLastObject];
        if ([view isKindOfClass:UIControl.class]) {
            UIControl *candidate = (id)view;
            NSString *kind = NSStringFromClass(candidate.class).lowercaseString;
            NSString *identifier = candidate.accessibilityIdentifier.lowercaseString;
            if ([kind containsString:@"playpause"] || [identifier containsString:@"playpause"] ||
                (![candidate isKindOfClass:NSClassFromString(@"YTPanelButton")] &&
                 NativePlaybackState(candidate) >= 0)) return candidate;
        }
        [views addObjectsFromArray:view.subviews];
    }
    return nil;
}
static void AttachNativeTransportProbe(UIView *controls, UIViewController *player) {
    if (!controls.window || !player) return;
    UIControl *control = NativeControlForPlayer(player);
    if (!control || ![control isDescendantOfView:controls]) {
        CFTimeInterval previous = [objc_getAssociatedObject(controls,&NativeTransportScanKey) doubleValue];
        CFTimeInterval now = CACurrentMediaTime();
        if (now-previous < 1.0) return;
        objc_setAssociatedObject(controls,&NativeTransportScanKey,@(now),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        control = NativeTransportCandidate(controls,player);
    }
    if (!control.window) return;
    YTNativeTransportProbe *probe = objc_getAssociatedObject(control,&NativeTransportProbeKey);
    if (!probe) {
        probe = [YTNativeTransportProbe new];
        [control addTarget:probe action:@selector(down:) forControlEvents:UIControlEventTouchDown];
        objc_setAssociatedObject(control,&NativeTransportProbeKey,probe,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NativeProbeAdd([NSString stringWithFormat:@"native control attached %@",NSStringFromClass(control.class)]);
    }
    id video = ReadObject(player, @"activeVideo");
    if (NativeControlForPlayer(player) == control && probe.player == player && probe.video == video) return;
    NSHashTable *binding = [NSHashTable weakObjectsHashTable];
    [binding addObject:control];
    objc_setAssociatedObject(player,&NativeTransportControlKey,binding,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    probe.player = player;
    probe.video = video;
    probe.lastEventState = NativePlaybackState(control);
    UpdatePanelFromNativeControl(player, control, probe.lastEventState);
    ProbePlaybackCallbacks(player, control);
    ProbePlaybackCallbacks(video, control);
    ProbePlaybackCallbacks(controls, control);
    ProbePlaybackCallbacks(ReadObject(controls, @"delegate"), control);
    ProbePlaybackCallbacks(ReadObject(video, @"delegate"), control);
    ProbePlaybackCallbacks(ReadObject(video, @"player"), control);
    ProbePlaybackCallbacks(ReadObject(video, @"playbackController"), control);
}
