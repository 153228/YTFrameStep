static NSArray *HistoryElementChildren(id element) {
    id children = ObjectValue(element,@"childElements");
    return [children isKindOfClass:NSArray.class] ? children : @[];
}

static NSDictionary *MatchHistoryCard(id root, NSSet<NSString *> *savedIDs) {
    static NSRegularExpression *videoField, *metadataField, *token;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        videoField = [NSRegularExpression regularExpressionWithPattern:
            @"(?i)\\b(video_?id)\\b\\s*:\\s*[\"']([A-Za-z0-9_-]{11})[\"']" options:0 error:NULL];
        metadataField = [NSRegularExpression regularExpressionWithPattern:
            @"(?i)\\b(title|video_title|author|author_name|channel_name|byline|thumbnail|thumbnail_url|watch_endpoint)\\s*[:{<]" options:0 error:NULL];
        token = [NSRegularExpression regularExpressionWithPattern:
            @"(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{11}(?![A-Za-z0-9_-])" options:0 error:NULL];
    });
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSMutableSet *fieldNames = [NSMutableSet set], *explicitIDs = [NSMutableSet set], *matchedIDs = [NSMutableSet set];
    NSUInteger textNodes = 0, inspected = 0;
    BOOL capped = NO, rootHasText = NO;
    for (NSUInteger index = 0; index < queue.count; index++) {
        id element = queue[index];
        if ([seen containsObject:element]) continue;
        [seen addObject:element];
        if (![element isKindOfClass:NSClassFromString(@"ELMElement")]) continue;
        inspected++;
        id raw = ObjectValue(element,@"protoText");
        NSString *proto = [raw isKindOfClass:NSString.class] ? raw : nil;
        if (index == 0) rootHasText = proto.length > 0;
        if (proto.length) {
            textNodes++;
            NSUInteger length = MIN(proto.length, 128000);
            if (proto.length > length) capped = YES;
            NSRange range = NSMakeRange(0,length);
            for (NSTextCheckingResult *m in [videoField matchesInString:proto options:0 range:range]) {
                [fieldNames addObject:[[proto substringWithRange:[m rangeAtIndex:1]] lowercaseString]];
                [explicitIDs addObject:[proto substringWithRange:[m rangeAtIndex:2]]];
            }
            for (NSTextCheckingResult *m in [metadataField matchesInString:proto options:0 range:range]) {
                [fieldNames addObject:[[proto substringWithRange:[m rangeAtIndex:1]] lowercaseString]];
            }
            if (savedIDs.count) {
                for (NSTextCheckingResult *m in [token matchesInString:proto options:0 range:range]) {
                    NSString *candidate = [proto substringWithRange:m.range];
                    if ([savedIDs containsObject:candidate]) [matchedIDs addObject:candidate];
                }
            }
        }
        NSArray *children = HistoryElementChildren(element);
        NSUInteger capacity = 24 - queue.count;
        if (children.count > capacity) capped = YES;
        for (NSUInteger i = 0; i < MIN(children.count,capacity); i++) [queue addObject:children[i]];
    }
    NSMutableSet *explicitMatches = [explicitIDs mutableCopy];
    [explicitMatches intersectSet:savedIDs];
    return @{
        @"elementsInspected":@(inspected), @"nodesWithProtoText":@(textNodes),
        @"rootHasProtoText":@(rootHasText), @"explicitVideoIDCount":@(explicitIDs.count),
        @"savedIDMatchesInVideoFields":@(explicitMatches.count), @"savedIDMatchesAnywhere":@(matchedIDs.count),
        @"knownFieldNames":[fieldNames.allObjects sortedArrayUsingSelector:@selector(compare:)], @"scanCapped":@(capped)
    };
}

static void MatchVisibleHistoryCards(UIView *view, NSSet<NSString *> *savedIDs,
                                     NSMutableArray *cards, NSUInteger *budget) {
    if (!view || !*budget || cards.count >= 12 || view.hidden) return;
    --*budget;
    if ([view isKindOfClass:UICollectionView.class]) {
        UICollectionView *list = (UICollectionView *)view;
        for (NSIndexPath *path in [list.indexPathsForVisibleItems sortedArrayUsingSelector:@selector(compare:)]) {
            if (cards.count >= 12) break;
            UICollectionViewCell *cell = [list cellForItemAtIndexPath:path];
            id element = ObjectValue(ObjectValue(cell,@"node"),@"element") ?: ObjectValue(cell,@"element");
            if ([element isKindOfClass:NSClassFromString(@"ELMElement")]) [cards addObject:MatchHistoryCard(element,savedIDs)];
        }
    }
    for (UIView *child in view.subviews) MatchVisibleHistoryCards(child,savedIDs,cards,budget);
}

