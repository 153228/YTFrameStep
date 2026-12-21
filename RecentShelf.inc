#import <objc/message.h>
#import <math.h>

static NSArray<NSString *> *PendingShelfClip;
static NSTimeInterval PendingShelfExpiry;
static double PendingShelfTarget;
extern BOOL YTFinishShelfJump(UIViewController *controller, NSString *videoID, double target);

void YTConfirmShelfPlayback(NSString *videoID, UIViewController *controller) {
    if (!NSThread.isMainThread || !PendingShelfClip || !controller) return;
    if (NSDate.date.timeIntervalSince1970 > PendingShelfExpiry) { PendingShelfClip = nil; return; }
    if (![videoID isEqualToString:PendingShelfClip.firstObject]) return;
    NSArray *request = PendingShelfClip;
    double target = PendingShelfTarget;
    __weak UIViewController *player = controller;
    for (NSNumber *delay in @[@80,@160,@300,@550,@900,@1450,@2200,@3500]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,delay.longLongValue*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
            UIViewController *current = player;
            if (!current || PendingShelfClip != request || NSDate.date.timeIntervalSince1970 > PendingShelfExpiry) return;
            if (!YTFinishShelfJump(current,videoID,target)) return;
            EditRecords(@[request],@{@"viewed":@((NSInteger)NSDate.date.timeIntervalSince1970)});
            PendingShelfClip = nil;
        });
    }
}
static void PlayShelfRecord(NSArray<NSString *> *key, double seconds, UIView *source) {
    NSString *videoID = key.firstObject;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"];
    if (videoID.length != 11 || [videoID stringByTrimmingCharactersInSet:allowed].length || !source.window) return;
    id command = [NSClassFromString(@"YTICommand") new];
    id endpoint = [NSClassFromString(@"YTIWatchEndpoint") new];
    Class eventClass = NSClassFromString(@"YTCommandResponderEvent");
    SEL factory = NSSelectorFromString(@"eventWithCommand:fromView:displayTitle:firstResponder:");
    SEL send = NSSelectorFromString(@"send");
    if (!command || !endpoint || ![eventClass respondsToSelector:factory]) return;
    @try {
        [endpoint setValue:videoID forKey:@"videoId"];
        [endpoint setValue:@((NSInteger)(isfinite(seconds) ? MAX(0,seconds) : 0)) forKey:@"startTimeSeconds"];
        [command setValue:endpoint forKey:@"watchEndpoint"];
        UIResponder *responder = source;
        while (responder && ![responder isKindOfClass:UIViewController.class]) responder = responder.nextResponder;
        id event = ((id (*)(id,SEL,id,id,id,id))objc_msgSend)(eventClass,factory,command,source,nil,responder);
        if (![event respondsToSelector:send]) return;
        PendingShelfClip = [key mutableCopy];
        PendingShelfTarget = isfinite(seconds) ? MAX(0,seconds) : 0;
        PendingShelfExpiry = NSDate.date.timeIntervalSince1970 + 15;
        ((void (*)(id,SEL))objc_msgSend)(event,send);
    } @catch (NSException *exception) { PendingShelfClip = nil; }
}

static NSArray<NSDictionary *> *RecentShelfRecords(NSDictionary *videos) {
    NSMutableArray *rows = [NSMutableArray array];
    NSMutableArray *saved = [NSMutableArray array];
    for (NSString *video in [videos.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id records = videos[video];
        if (![records isKindOfClass:NSArray.class]) continue;
        for (NSDictionary *record in [records reverseObjectEnumerator]) {
            if (![record isKindOfClass:NSDictionary.class] || ![record[@"id"] isKindOfClass:NSString.class]) continue;
            id viewed = record[@"viewed"], savedAt = record[@"savedAt"];
            NSDictionary *row = @{@"key":@[video,record[@"id"]],@"record":record,
                @"viewed":[viewed isKindOfClass:NSNumber.class] ? viewed : @0,
                @"savedAt":[savedAt isKindOfClass:NSNumber.class] ? savedAt : @0};
            if ([row[@"viewed"] doubleValue] > 0) [rows addObject:row];
            else [saved addObject:row];
        }
    }
    [rows addObjectsFromArray:saved];
    [rows sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double recentA = MAX([a[@"viewed"] doubleValue],[a[@"savedAt"] doubleValue]);
        double recentB = MAX([b[@"viewed"] doubleValue],[b[@"savedAt"] doubleValue]);
        return [@(recentB) compare:@(recentA)];
    }];
    return rows.count > 10 ? [rows subarrayWithRange:NSMakeRange(0,10)] : rows;
}

static UILabel *ShelfLabel(CGRect frame, NSString *value, CGFloat size, UIFontWeight weight, UIColor *color) {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    label.text = value;
    return label;
}

// Card geometry follows the editor's libraryShelf page.
static void PopulateRecentShelf(UIScrollView *scroll, NSArray<NSDictionary *> *rows) {
    for (UIView *child in scroll.subviews.copy) [child removeFromSuperview];
    CGFloat x = 16;
    for (NSDictionary *row in rows) {
        NSDictionary *record = row[@"record"];
        UIButton *card = [[UIButton alloc] initWithFrame:CGRectMake(x,0,144,142)];
        UIImageView *cover = [[UIImageView alloc] initWithFrame:CGRectMake(0,0,144,81)];
        cover.backgroundColor = [UIColor colorWithRed:48./255 green:59./255 blue:83./255 alpha:1];
        cover.contentMode = UIViewContentModeScaleAspectFill;
        cover.clipsToBounds = YES;
        cover.layer.cornerRadius = 8;
        cover.layer.cornerCurve = kCACornerCurveContinuous;
        NSData *data = record[@"cover"];
        if ([data isKindOfClass:NSData.class]) cover.image = [UIImage imageWithData:data];
        [card addSubview:cover];

        double start = [record[@"start"] doubleValue];
        NSInteger seconds = isfinite(start) ? MAX(0,(NSInteger)start) : 0;
        UILabel *time = ShelfLabel(CGRectZero,[NSString stringWithFormat:@"%ld:%02ld",(long)(seconds/60),(long)(seconds%60)],11,UIFontWeightMedium,UIColor.whiteColor);
        [time sizeToFit];
        CGFloat width = CGRectGetWidth(time.frame) + 6;
        time.frame = CGRectMake(140-width,59,width,18);
        time.textAlignment = NSTextAlignmentCenter;
        time.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.5];
        time.layer.cornerRadius = 5;
        time.clipsToBounds = YES;
        [card addSubview:time];

        NSString *name = record[@"name"] ?: @"";
        NSString *athlete = record[@"athlete"] ?: @"";
        UILabel *title = ShelfLabel(CGRectMake(0,89,144,38),name,15,UIFontWeightRegular,UIColor.labelColor);
        title.numberOfLines = 2;
        title.lineBreakMode = NSLineBreakByClipping;
        [title sizeToFit];
        CGRect frame = title.frame;
        frame.size.width = 144;
        title.frame = frame;
        if (name.length) [card addSubview:title];
        CGFloat athleteY = name.length ? MAX(108,CGRectGetMaxY(title.frame)) : 89;
        [card addSubview:ShelfLabel(CGRectMake(0,athleteY,144,19),athlete,15,UIFontWeightRegular,UIColor.secondaryLabelColor)];
        card.accessibilityLabel = name.length ? name : athlete;
        __weak UIButton *source = card;
        [card addAction:[UIAction actionWithHandler:^(UIAction *action) {
            UIResponder *r = source;
            while (r && ![r isKindOfClass:UIViewController.class]) r = r.nextResponder;
            UIViewController *host = (id)r;
            if (!host || host.presentedViewController) return;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"跳到片段起点？" message:name preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"跳始" style:UIAlertActionStyleDefault handler:^(UIAlertAction *choice) {
                PlayShelfRecord(row[@"key"],start,source);
            }]];
            [host presentViewController:alert animated:YES completion:nil];
        }]
      forControlEvents:UIControlEventTouchUpInside];
        [scroll addSubview:card];
        x += 160;
    }
    scroll.contentSize = CGSizeMake(x,142);
}

