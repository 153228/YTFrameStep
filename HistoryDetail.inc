static NSString *DetailType(id value) {
    return value ? NSStringFromClass([value class]) : @"";
}

static id DetailRead(id object, NSString *getter, NSArray *arguments, NSMutableDictionary *methods) {
    SEL selector = NSSelectorFromString(getter);
    NSMethodSignature *signature = [object methodSignatureForSelector:selector];
    if (!signature) return nil;
    methods[[NSString stringWithFormat:@"%@ %@",DetailType(object),getter]] =
        [NSString stringWithUTF8String:signature.methodReturnType] ?: @"";
    if (signature.numberOfArguments != arguments.count + 2 || signature.methodReturnType[0] != '@') return nil;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        if ([signature getArgumentTypeAtIndex:i+2][0] != '@') return nil;
    }
    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.selector = selector;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        __unsafe_unretained id argument = arguments[i];
        [invocation setArgument:&argument atIndex:i+2];
    }
    @try {
        [invocation invokeWithTarget:object];
        __unsafe_unretained id result = nil;
        [invocation getReturnValue:&result];
        return result;
    } @catch (NSException *exception) {
        return nil;
    }
}

static void DetailModel(id object, NSString *path, NSSet *savedIDs, NSMutableArray *findings,
                        NSMutableDictionary *methods, NSHashTable *seen, NSUInteger depth) {
    if (!object || [seen containsObject:object] || depth > 4 || findings.count >= 30) return;
    [seen addObject:object];
    NSString *type = DetailType(object);
    NSMutableDictionary *finding = [@{@"path":path,@"class":type} mutableCopy];
    [findings addObject:finding];
    if (![type hasPrefix:@"YT"] && ![type hasPrefix:@"AS"] && ![type hasPrefix:@"ELM"] && ![type hasPrefix:@"_AS"]) return;
    for (NSString *key in @[@"videoId",@"videoID",@"contentVideoID"]) {
        id value = DetailRead(object,key,@[],methods);
        if ([value isKindOfClass:NSString.class] && [value length] == 11) {
            finding[@"videoIDField"] = key;
            finding[@"matchesSavedVideo"] = @([savedIDs containsObject:value]);
            break;
        }
    }
    NSMutableArray *available = [NSMutableArray array];
    for (NSString *key in @[@"title",@"author",@"ownerText",@"shortBylineText",@"longBylineText",@"thumbnail"]) {
        if (DetailRead(object,key,@[],methods)) [available addObject:key];
    }
    if (available.count) finding[@"availableFields"] = available;
    if ([type isEqualToString:@"ELMElement"]) finding[@"elementProbe"] = MatchHistoryCard(object,savedIDs);
    for (NSString *key in @[@"videoRenderer",@"videoWithContextRenderer",@"compactVideoRenderer",@"renderer",
                            @"viewModel",@"model",@"nodeModel",@"element",@"videoData",
                            @"navigationEndpoint",@"command",@"watchEndpoint",@"onTap"]) {
        id nested = DetailRead(object,key,@[],methods);
        if (nested) DetailModel(nested,[path stringByAppendingFormat:@".%@",key],savedIDs,findings,methods,seen,depth+1);
    }
}

#include "HistoryRenderer.inc"

static NSDictionary *CaptureHistoryDetail(UICollectionView *list) {
    NSDictionary *videos = [NSUserDefaults.standardUserDefaults dictionaryForKey:ClipStore] ?: @{};
    NSMutableSet *saved = [NSMutableSet set];
    for (NSString *key in videos) {
        id records = videos[key];
        if ([records isKindOfClass:NSArray.class] && [records count]) [saved addObject:key];
    }
    NSMutableDictionary *methods = [NSMutableDictionary dictionary];
    NSMutableArray *rows = [NSMutableArray array], *controllers = [NSMutableArray array];
    id source = DetailRead(list,@"asyncDataSource",@[],methods);
    id node = DetailRead(list,@"collectionNode",@[],methods);
    id dataController = DetailRead(list,@"dataController",@[],methods);
    NSMutableArray *rendererFindings = [NSMutableArray array];
    NSMutableDictionary *matches = [NSMutableDictionary dictionary];
    NSHashTable *rendererSeen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSUInteger rendererBudget = 320;
    id model = DetailRead(source,@"model",@[],methods);
    InspectHistoryRenderer(model,@"asyncSource.model",saved,rendererFindings,methods,rendererSeen,matches,0,&rendererBudget);
    for (UIResponder *r = list; r; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) [controllers addObject:DetailType(r)];
    }
    for (NSIndexPath *index in [list.indexPathsForVisibleItems sortedArrayUsingSelector:@selector(compare:)]) {
        if (rows.count >= 8) break;
        UICollectionViewCell *cell = [list cellForItemAtIndexPath:index];
        if (!cell) continue;
        NSMutableArray *findings = [NSMutableArray array];
        NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
        id cellNode = DetailRead(cell,@"node",@[],methods);
        DetailModel(cell,@"cell",saved,findings,methods,seen,0);
        DetailModel(cellNode,@"cell.node",saved,findings,methods,seen,0);
        NSUInteger cellBudget = 40;
        InspectHistoryRenderer(cell,@"cell",saved,rendererFindings,methods,rendererSeen,matches,0,&cellBudget);
        DetailModel(DetailRead(cell,@"element",@[],methods),@"cell.element",saved,findings,methods,seen,0);
        NSIndexPath *nodeIndex = index;
        id converted = DetailRead(list,@"convertIndexPathToCollectionNode:",@[index],methods);
        if ([converted isKindOfClass:NSIndexPath.class]) nodeIndex = converted;
        if (node) {
            id model = DetailRead(source,@"collectionNode:nodeModelForItemAtIndexPath:",@[node,nodeIndex],methods);
            DetailModel(model,@"asyncSource.nodeModel",saved,findings,methods,seen,0);
        }
        if (dataController) {
            id model = DetailRead(list,@"dataController:nodeModelForItemAtIndexPath:",@[dataController,index],methods);
            DetailModel(model,@"list.nodeModel",saved,findings,methods,seen,0);
        }
        [rows addObject:@{@"section":@(index.section),@"item":@(index.item),@"cellClass":DetailType(cell),@"models":findings}];
    }
    if (matches.count) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSMutableDictionary *cache = [[defaults dictionaryForKey:@"YTTimeProbe.VideoInfo.v1"] mutableCopy] ?: [NSMutableDictionary dictionary];
        [matches enumerateKeysAndObjectsUsingBlock:^(NSString *videoID, NSDictionary *fields, BOOL *stop) {
            NSMutableDictionary *entry = [cache[videoID] mutableCopy] ?: [NSMutableDictionary dictionary];
            [entry addEntriesFromDictionary:fields];
            cache[videoID] = entry;
        }];
        [defaults setObject:cache forKey:@"YTTimeProbe.VideoInfo.v1"];
    }
    return @{@"probeVersion":@"0.2.80", @"youtube":NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"",
             @"collection":DetailType(list),@"layout":DetailType(list.collectionViewLayout),
             @"dataSource":DetailType(list.dataSource),@"asyncSource":DetailType(source),
             @"collectionNode":DetailType(node),@"dataController":DetailType(dataController),@"controllers":controllers,
             @"savedVideoCount":@(saved.count),@"rows":rows,@"methodReturns":methods,
             @"rendererFindings":rendererFindings,@"matchedVideosWithMetadata":@(matches.count)};
}

#include "CoverComparison.inc"

@interface YTClipHistoryDetailProbe : NSObject <UIGestureRecognizerDelegate>
+ (void)attachToWindow:(UIWindow *)window;
@end
@implementation YTClipHistoryDetailProbe
+ (void)attachToWindow:(UIWindow *)window {
    static char attachmentKey;
    if (!window || objc_getAssociatedObject(window,&attachmentKey)) return;
    YTClipHistoryDetailProbe *target = [self new];
    UILongPressGestureRecognizer *gesture = [[UILongPressGestureRecognizer alloc] initWithTarget:target action:@selector(pressed:)];
    gesture.numberOfTouchesRequired = 2;
    gesture.minimumPressDuration = 1;
    gesture.cancelsTouchesInView = NO;
    gesture.delegate = target;
    [window addGestureRecognizer:gesture];
    objc_setAssociatedObject(window,&attachmentKey,target,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    return YES;
}
- (void)pressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIWindow *window = (UIWindow *)gesture.view;
    CGPoint point = [gesture locationInView:window];
    UIView *hit = [window hitTest:point withEvent:nil];
    UICollectionView *list = nil;
    UICollectionView *fallback = nil;
    for (UIView *v = hit; v; v = v.superview) {
        if (!fallback && [v isKindOfClass:UICollectionView.class]) fallback = (UICollectionView *)v;
        if ([v isKindOfClass:NSClassFromString(@"YTAsyncCollectionView")]) { list = (UICollectionView *)v; break; }
    }
    list = list ?: fallback;
    if (!list || !list.visibleCells.count || Active(list.collectionViewLayout)) return;
    UIResponder *r = list;
    while (r && ![r isKindOfClass:UIViewController.class]) r = r.nextResponder;
    UIViewController *host = (UIViewController *)r;
    if (!host || host.presentedViewController) return;
    UIAlertController *check = [UIAlertController alertControllerWithTitle:@"导出历史记录详情探查？"
        message:@"请确认当前页面是 YouTube 的观看历史记录。" preferredStyle:UIAlertControllerStyleAlert];
    [check addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [check addAction:[UIAlertAction actionWithTitle:@"对比封面" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
            if (host.viewIfLoaded.window && !host.presentedViewController) ChooseCoverComparison(host,list,point);
        });
    }]];
    [check addAction:[UIAlertAction actionWithTitle:@"导出" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSDictionary *capture = CaptureHistoryDetail(list);
        NSData *json = [NSJSONSerialization dataWithJSONObject:capture options:NSJSONWritingPrettyPrinted error:NULL];
        NSURL *url = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:@"YTClipHistoryDetail-0.2.80.json"];
        if (![json writeToURL:url atomically:YES]) return;
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        share.popoverPresentationController.sourceView = list;
        share.popoverPresentationController.sourceRect = [window convertRect:CGRectMake(point.x,point.y,1,1) toView:list];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (host.viewIfLoaded.window && !host.presentedViewController) {
                [host presentViewController:share animated:YES completion:nil];
            }
        });
    }]];
    [host presentViewController:check animated:YES completion:nil];
}
@end

