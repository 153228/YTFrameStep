#import "LibraryBridge.inc"
#import "RecentShelf.inc"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// Reserve space in collection content coordinates; keep YouTube's data source and indexes intact.
static const CGFloat EntryHeight = 56;
static NSHashTable<UICollectionView *> *ClipShelfLists;
void YTRefreshClipShelves(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ YTRefreshClipShelves(); });
        return;
    }
    for (UICollectionView *list in ClipShelfLists) [list setNeedsLayout];
}
static char stateKey;
static IMP oldLayout, oldElements, oldItem, oldSize;
@interface ShelfState : NSObject
@property NSInteger section;
@property CGFloat height;
@property(nonatomic,strong) NSArray *recent;
@property(nonatomic,strong) NSDictionary *clipSnapshot;
@property(nonatomic,strong) UIScrollView *strip;
@property BOOL validated;
@property(nonatomic,weak) id model;
@property(nonatomic,strong) UIButton *button;
@end
@implementation ShelfState
@end

static id ObjectValue(id receiver, NSString *key) {
    SEL sel = NSSelectorFromString(key);
    NSMethodSignature *sig = [receiver methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 2 || sig.methodReturnType[0] != '@') return nil;
    return ((id (*)(id,SEL))[receiver methodForSelector:sel])(receiver,sel);
}
static NSUInteger Labels(UIView *v) {
    if (v.hidden || v.alpha < 0.01) return 0;
    static NSSet *history, *library;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        history = [NSSet setWithArray:@[@"历史记录",@"歷史記錄",@"观看记录",@"觀看紀錄",@"History"]];
        library = [NSSet setWithArray:@[@"媒体库",@"媒體庫",@"Library"]];
    });
    NSString *title = [v isKindOfClass:UILabel.class] ? ((UILabel *)v).text : nil;
    NSUInteger flags = 0;
    for (NSString *s in @[title ?: @"",v.accessibilityLabel ?: @""]) {
        if ([history containsObject:s]) flags |= 1;
        if ([library containsObject:s]) flags |= 2;
    }
    for (UIView *child in v.subviews) flags |= Labels(child);
    return flags;
}
static ShelfState *Active(UICollectionViewLayout *layout) {
    ShelfState *s = objc_getAssociatedObject(layout.collectionView,&stateKey);
    return s.validated ? s : nil;
}
static UICollectionViewLayoutAttributes *Shift(UICollectionViewLayoutAttributes *a, ShelfState *s) {
    if (!a || !s || a.indexPath.section < s.section) return a;
    UICollectionViewLayoutAttributes *copy = [a copy];
    copy.frame = CGRectOffset(a.frame,0,s.height);
    return copy;
}
static __thread unsigned querying;
static NSArray *Elements(UICollectionViewLayout *l, SEL cmd, CGRect rect) {
    ShelfState *s = Active(l);
    CGRect query = s ? CGRectUnion(rect,CGRectOffset(rect,0,-s.height)) : rect;
    NSArray *base;
    querying++;
    @try { base = ((NSArray *(*)(id,SEL,CGRect))oldElements)(l,cmd,query); }
    @finally { querying--; }
    if (!s) return base;
    NSMutableArray *out = [NSMutableArray array];
    for (UICollectionViewLayoutAttributes *a in base) {
        UICollectionViewLayoutAttributes *b = Shift(a,s);
        if (CGRectIntersectsRect(b.frame,rect)) [out addObject:b];
    }
    return out;
}
static id Item(UICollectionViewLayout *l,SEL cmd,NSIndexPath *path) {
    id a = ((id (*)(id,SEL,id))oldItem)(l,cmd,path);
    return querying ? a : Shift(a,Active(l));
}
static CGSize ShelfCollectionViewContentSize(UICollectionViewLayout *l,SEL cmd) {
    CGSize size = ((CGSize (*)(id,SEL))oldSize)(l,cmd);
    size.height += Active(l).height;
    return size;
}
static void InspectHistoryModel(id object, NSString *path, NSMutableSet *types, NSUInteger depth) {
    if (!object || depth > 2) return;
    NSString *className = NSStringFromClass([object class]);
    [types addObject:[NSString stringWithFormat:@"%@ = %@",path,className]];
    if (![className hasPrefix:@"ELM"] && ![className hasPrefix:@"YT"]) return;
    unsigned count = 0;
    Method *methods = class_copyMethodList([object class],&count);
    for (unsigned i = 0; i < count; i++) {
        NSString *selector = NSStringFromSelector(method_getName(methods[i]));
        for (NSString *term in @[@"video",@"command",@"endpoint",@"data",@"model",@"component",@"render",@"bind",@"template"]) {
            if ([selector localizedCaseInsensitiveContainsString:term]) {
                [types addObject:[NSString stringWithFormat:@"%@ %@",className,selector]];
                break;
            }
        }
    }
    free(methods);
    if ([className isEqualToString:@"ELMElement"]) {
        for (Class cls in @[[object class], object_getClass([object class])]) {
            unsigned methodCount = 0;
            Method *surface = class_copyMethodList(cls,&methodCount);
            for (unsigned i = 0; i < methodCount; i++) {
                [types addObject:[NSString stringWithFormat:@"%@ %c%@",className,class_isMetaClass(cls) ? '+' : '-',
                    NSStringFromSelector(method_getName(surface[i]))]];
            }
            free(surface);
        }
    }
    for (Class cls = [object class]; cls && cls != NSObject.class; cls = class_getSuperclass(cls)) {
        unsigned ivarCount = 0;
        Ivar *fields = class_copyIvarList(cls,&ivarCount);
        for (unsigned i = 0; i < ivarCount; i++) {
            const char *name = ivar_getName(fields[i]);
            const char *encoding = ivar_getTypeEncoding(fields[i]);
            if (name && encoding) {
                [types addObject:[NSString stringWithFormat:@"%@ field %s %s",NSStringFromClass(cls),name,encoding]];
            }
        }
        free(fields);
    }
    if (depth == 2) return;
    for (NSString *key in @[@"element",@"model",@"viewModel",@"renderer",@"component",@"command",@"watchEndpoint",@"data",@"templateContext"]) {
        id nested = ObjectValue(object,key);
        if (nested && nested != object) InspectHistoryModel(nested,[path stringByAppendingFormat:@".%@",key],types,depth+1);
    }
}

static void CollectHistoryTypes(UIView *view, NSMutableSet *types, NSUInteger *budget) {
    if (!view || !*budget) return;
    --*budget;
    [types addObject:NSStringFromClass(view.class)];
    id node = ObjectValue(view,@"node");
    for (id object in @[view, node ?: NSNull.null]) {
        Class type = [object class];
        NSString *name = NSStringFromClass(type);
        if (![name hasPrefix:@"YT"] && ![name hasPrefix:@"ELM"] && ![name hasPrefix:@"AS"] && ![name hasPrefix:@"_AS"]) continue;
        [types addObject:name];
        unsigned count = 0;
        Method *methods = class_copyMethodList(type,&count);
        for (unsigned i = 0; i < count; i++) {
            NSString *selector = NSStringFromSelector(method_getName(methods[i]));
            for (NSString *term in @[@"model", @"renderer", @"video", @"configure", @"thumbnail", @"collection"]) {
                if ([selector localizedCaseInsensitiveContainsString:term]) {
                    [types addObject:[NSString stringWithFormat:@"%@ %@",name,selector]];
                    break;
                }
            }
        }
        free(methods);
    }
    if ([view isKindOfClass:UICollectionView.class]) {
        UICollectionView *list = (id)view;
        for (id source in @[(id)list.dataSource ?: NSNull.null, ObjectValue(list,@"asyncDataSource") ?: NSNull.null]) {
            [types addObject:[NSString stringWithFormat:@"history data source %@",NSStringFromClass([source class])]];
        }
        for (UICollectionViewCell *cell in list.visibleCells) {
            id cellNode = ObjectValue(cell,@"node");
            for (NSString *key in @[@"model",@"viewModel",@"nodeModel",@"renderer",@"element",@"payload"]) {
                id model = ObjectValue(cellNode,key) ?: ObjectValue(cell,key);
                if (model) InspectHistoryModel(model,[@"history card." stringByAppendingString:key],types,0);
            }
            CollectHistoryTypes(cell,types,budget);
        }
    }
    for (UIView *child in view.subviews) CollectHistoryTypes(child,types,budget);
}

#include "HistoryMatch.inc"
#include "HistoryDetail.inc"

@interface YTClipHistoryProbe : NSObject
+ (void)pressed:(UILongPressGestureRecognizer *)gesture;
@end
@implementation YTClipHistoryProbe
+ (void)pressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan ||
        ![gesture.view.superview isKindOfClass:UICollectionView.class]) return;
    UICollectionView *list = (id)gesture.view.superview;
    ShelfState *state = objc_getAssociatedObject(list,&stateKey);
    UICollectionViewCell *cell = state.validated && state.section >= 1
        ? [list cellForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:state.section-1]] : nil;
    BOOL hasVisibleHistory = cell && (Labels(cell) & 1);
    NSMutableSet *types = [NSMutableSet set];
    NSUInteger budget = 500;
    if (hasVisibleHistory) CollectHistoryTypes(cell,types,&budget);
    NSDictionary *videos = [NSUserDefaults.standardUserDefaults dictionaryForKey:ClipStore] ?: @{};
    NSMutableSet *savedIDs = [NSMutableSet set];
    for (NSString *videoID in videos) {
        id records = videos[videoID];
        if ([records isKindOfClass:NSArray.class] && [records count]) [savedIDs addObject:videoID];
    }
    NSMutableArray *cards = [NSMutableArray array];
    NSUInteger viewBudget = 400;
    if (hasVisibleHistory) MatchVisibleHistoryCards(cell,savedIDs,cards,&viewBudget);
    NSDictionary *data = @{@"youtube":NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"",
                            @"probeVersion":@"0.2.77",
                            @"pluginVersion":@"0.3.35",
                            @"savedVideoCount":@(savedIDs.count),
                            @"clipLibraryNavigation":[YTClipLibraryDiagnostics snapshot],
                            @"visibleHistoryCards":cards,
                            @"historyTypes":[types.allObjects sortedArrayUsingSelector:@selector(compare:)]};
    NSURL *url = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:@"YTFrameStep-0.3.35-Diagnostics.json"];
    NSData *json = [NSJSONSerialization dataWithJSONObject:data options:NSJSONWritingPrettyPrinted error:NULL];
    if (![json writeToURL:url atomically:YES]) return;
    UIResponder *r = list;
    while (r && ![r isKindOfClass:UIViewController.class]) r = r.nextResponder;
    UIViewController *host = (id)r;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = gesture.view;
    share.popoverPresentationController.sourceRect = gesture.view.bounds;
    [host presentViewController:share animated:YES completion:nil];
}
@end


static UIButton *MakeButton(void) {
    UIButtonConfiguration *cfg = UIButtonConfiguration.plainButtonConfiguration;
    cfg.attributedTitle = [[NSAttributedString alloc] initWithString:@"片段库" attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:20 weight:UIFontWeightBold]
    }];
    cfg.image = [UIImage systemImageNamed:@"chevron.forward"];
    cfg.imagePlacement = NSDirectionalRectEdgeTrailing;
    cfg.imagePadding = 8;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(0, 16, 0, 0);
    cfg.baseForegroundColor = UIColor.labelColor;
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    b.backgroundColor = UIColor.clearColor;
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    __weak UIButton *weakButton = b;
    [b addAction:[UIAction actionWithHandler:^(UIAction *action) {
        UIResponder *r = weakButton; while (r && ![r isKindOfClass:UIViewController.class]) r = r.nextResponder; UIViewController *vc = (id)r;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        OpenClips(vc);
    }] forControlEvents:UIControlEventTouchUpInside];
    [b addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:YTClipHistoryProbe.class action:@selector(pressed:)]];
    return b;
}
static void Layout(UICollectionView *list,SEL cmd) {
    ((void (*)(id,SEL))oldLayout)(list,cmd);
    UICollectionViewLayout *layout = list.collectionViewLayout;
    if (![layout isKindOfClass:NSClassFromString(@"YTSeparatorCollectionViewFlowLayout")]) return;
    ShelfState *s = objc_getAssociatedObject(list,&stateKey);
    id source = ObjectValue(list,@"asyncDataSource");
    id model = ObjectValue(source,@"model");
    BOOL eligible = [model isKindOfClass:NSClassFromString(@"YTISectionListRenderer")];
    BOOL previous = s.validated;
    NSInteger oldSection = s.section;
    CGFloat oldHeight = s.height;
    if (s && (!eligible || s.model != model)) s.validated = NO;
    NSIndexPath *history = nil, *library = nil;
    for (UICollectionViewCell *cell in eligible ? list.visibleCells : @[]) {
        NSIndexPath *path = [list indexPathForCell:cell];
        if (path && path.item == 0) {
            NSUInteger flags = Labels(cell);
            if (flags & 1) history = path;
            if (flags & 2) library = path;
            if (s.validated && ((path.section == s.section && !(flags & 2)) ||
                (path.section == s.section-1 && !(flags & 1)))) s.validated = NO;
        }
    }
    if (history && library && library.section == history.section+1) {
        id renderers = ObjectValue(model,@"sectionRenderers");
        if ([renderers respondsToSelector:@selector(count)] && [renderers count] > library.section) {
            if (!s) {
                s = [ShelfState new];
                objc_setAssociatedObject(list,&stateKey,s,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            s.model = model; s.section = library.section; s.validated = YES;
        }
    }
    if (s.validated) {
        [YTClipHistoryDetailProbe attachToWindow:list.window];
        if (!ClipShelfLists) ClipShelfLists = [NSHashTable weakObjectsHashTable];
        [ClipShelfLists addObject:list];
        NSDictionary *videos = [NSUserDefaults.standardUserDefaults dictionaryForKey:ClipStore] ?: @{};
        BOOL changed = ![s.clipSnapshot isEqual:videos];
        NSArray *recent = changed ? RecentShelfRecords(videos) : s.recent;
        s.clipSnapshot = videos;
        s.height = recent.count ? 218 : EntryHeight;
        if (![s.recent isEqual:recent]) {
            s.recent = recent;
            if (!s.strip) {
                s.strip = [UIScrollView new];
                s.strip.showsHorizontalScrollIndicator = NO;
                s.strip.alwaysBounceHorizontal = YES;
                s.strip.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
            }
            PopulateRecentShelf(s.strip,recent);
        }
    }
    if (previous != s.validated || (s.validated && (oldSection != s.section || oldHeight != s.height))) [layout invalidateLayout];
    if (!s.validated) { [s.button removeFromSuperview]; [s.strip removeFromSuperview]; return; }
    NSIndexPath *p = [NSIndexPath indexPathForItem:0 inSection:s.section];
    if (p.section >= list.numberOfSections || ![list numberOfItemsInSection:p.section]) return;
    UICollectionViewLayoutAttributes *a = ((id (*)(id,SEL,id))oldItem)(layout,@selector(layoutAttributesForItemAtIndexPath:),p);
    if (!a) { [s.button removeFromSuperview]; [s.strip removeFromSuperview]; return; }
    if (!s.button) s.button = MakeButton();
    if (!s.button.superview) [list addSubview:s.button];
    s.button.frame = CGRectMake(CGRectGetMinX(a.frame),CGRectGetMinY(a.frame),CGRectGetWidth(a.frame),EntryHeight);
    [list bringSubviewToFront:s.button];
    if (s.recent.count) {
        if (!s.strip.superview) [list addSubview:s.strip];
        s.strip.frame = CGRectMake(CGRectGetMinX(a.frame),CGRectGetMinY(a.frame)+57,CGRectGetWidth(a.frame),142);
        [list bringSubviewToFront:s.strip];
    } else {
        [s.strip removeFromSuperview];
    }
}
static IMP Install(Class c, SEL selector, IMP replacement) {
    Method m = class_getInstanceMethod(c,selector);
    IMP orig = method_getImplementation(m);
    class_replaceMethod(c,selector,replacement,method_getTypeEncoding(m));
    return orig;
}
__attribute__((constructor)) static void Start(void) {
    dispatch_async(dispatch_get_main_queue(),^{
        if (![NSBundle.mainBundle.bundleIdentifier isEqual:@"com.google.ios.youtube"]) return;
        Class c = NSClassFromString(@"YTAsyncCollectionView"), l = NSClassFromString(@"YTSeparatorCollectionViewFlowLayout");
        if (!c || !l) return;
        oldItem = Install(l,@selector(layoutAttributesForItemAtIndexPath:),(IMP)Item);
        oldElements = Install(l,@selector(layoutAttributesForElementsInRect:),(IMP)Elements);
        oldSize = Install(l,@selector(collectionViewContentSize),(IMP)ShelfCollectionViewContentSize);
        oldLayout = Install(c,@selector(layoutSubviews),(IMP)Layout);
    });
}
