- (void)installGlassPanelIn:(UIViewController *)owner {
    if (@available(iOS 26.0, *)) {
        Class factory = NSClassFromString(@"YTGlassPanelBridge");
        if (!factory || owner.viewIfLoaded != self) return;
        NSMutableDictionary *layout = [NSMutableDictionary dictionary];
        for (NSString *name in @[@"main", @"mainCollapsed", @"compact", @"clips"]) {
            NSDictionary *page = PanelPage(name);
            if (!page.count) return;
            if ([name isEqualToString:@"clips"]) {
                NSMutableDictionary *clips = [page mutableCopy];
                NSMutableDictionary *items = [page[@"items"] mutableCopy];
                [items removeObjectsForKeys:@[@"小面板", @"主面板"]];
                clips[@"items"] = items;
                layout[name] = clips;
            } else layout[name] = page;
        }
        __weak typeof(self) weakSelf = self;
        self.glassBridge = [[factory alloc] initWithLayout:layout activate:^(NSString *action, NSString *row) {
            [weakSelf activateGlassControl:action row:row];
        }];
        UIViewController *host = [self.glassBridge makeController];
        if (!host) { self.glassBridge = nil; return; }
        [owner addChildViewController:host];
        host.view.backgroundColor = UIColor.clearColor;
        [self insertSubview:host.view belowSubview:self.wakeShield];
        [host didMoveToParentViewController:owner];
        self.glassHost = host;
        self.surface.hidden = YES;
        self.surface.accessibilityElementsHidden = YES;
        [self note:@"panel renderer=SwiftUI Liquid Glass"];
    }
}

- (UIView *)glassControlContainer {
    if (self.showingClipPage) return self.clipPage;
    return self.compactMode ? self.compactContents : self.contents;
}

- (void)publishGlassPanel {
    [self publishEdgePanel];
    if (!self.glassBridge || _closing || (self.edgeBridge && !self.showingClipPage)) return;
    NSString *page = self.showingClipPage ? @"clips" : self.compactMode ? @"compact" :
        _mainFolded ? @"mainCollapsed" : @"main";
    NSMutableDictionary *controls = [NSMutableDictionary dictionary];
    for (UIView *view in [self glassControlContainer].subviews) {
        if (![view isKindOfClass:YTPanelButton.class]) continue;
        NSString *key = objc_getAssociatedObject(view, &MainLayoutRoleKey);
        if (!key) continue;
        YTPanelButton *button = (id)view;
        controls[key] = @{
            @"symbol": button.displayedSymbol ?: button.stateSymbols.firstObject ?: @"circle",
            @"active": @(button.showingActive),
            @"enabled": @(button.enabled),
            @"hidden": @(button.hidden || button.glyph.hidden && _initialTransportSampling),
            @"feedback": @(button.feedbackGeneration != 0),
            @"label": button.accessibilityLabel ?: key
        };
    }
    [self.glassBridge updateWithState:@{
        @"page": page,
        @"fps": self.status.text ?: @"—",
        @"foldFromBottom": @(_foldFromBottom),
        @"buttons": controls,
        @"clipsReady": @(self.glassClipsReady),
        @"stepReady": @(self.glassStepsReady),
        @"transportReady": @(self.transportButton.enabled),
        @"seeking": @(self.seeking),
        @"playing": @(((YTPanelButton *)self.transportButton).showingActive),
        @"activeClip": (_looping ? self.playingSavedClipID : nil) ?: @"",
        @"repeating": @(_looping && _repeatRange),
        @"emptyText": self.clipQuery.length ? @"未找到匹配的片段" : @"还没有保存的片段"
    } rows:self.showingClipPage ? self.glassRows ?: @[] : @[]];
}

- (void)loadGlassClipRecords:(NSArray<NSDictionary *> *)records {
    self.shownClips = records;
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:records.count];
    NSMutableDictionary *mapping = [NSMutableDictionary dictionaryWithCapacity:records.count];
    for (NSDictionary *record in records) {
        NSString *key = Text(record[@"id"], @"");
        if (!key.length || mapping[key]) key = [NSString stringWithFormat:@"legacy-%lu", (unsigned long)rows.count];
        mapping[key] = record;
        double seconds = ReadClipNumber(record, @"startPTS", NO);
        if (!isfinite(seconds)) seconds = ReadClipNumber(record, @"start", NO);
        long long whole = isfinite(seconds) && seconds >= 0 && seconds < 0x1p62 ? (long long)seconds : 0;
        NSString *time = whole >= 3600 ?
            [NSString stringWithFormat:@"%lld:%02lld:%02lld", whole / 3600, (whole / 60) % 60, whole % 60] :
            [NSString stringWithFormat:@"%lld:%02lld", whole / 60, whole % 60];
        [rows addObject:@{
            @"id": key,
            @"name": Text(record[@"name"], @""),
            @"athlete": Text(record[@"athlete"], @""),
            @"time": time,
            @"cover": [record[@"cover"] isKindOfClass:NSData.class] ? record[@"cover"] : [NSData data]
        }];
    }
    self.glassRows = rows;
    self.glassRecords = mapping;
}

- (void)activateGlassControl:(NSString *)action row:(NSString *)row {
    if (_closing || _changingSize || !self.window) return;
    [self panelTouchActive:YES];
    if (!row.length) {
        for (UIView *view in [self glassControlContainer].subviews) {
            if (![view isKindOfClass:YTPanelButton.class]) continue;
            if (![objc_getAssociatedObject(view, &MainLayoutRoleKey) isEqual:action]) continue;
            UIButton *button = (id)view;
            if (button.enabled && !button.hidden)
                [button sendActionsForControlEvents:UIControlEventTouchUpInside];
            break;
        }
    } else if (self.showingClipPage && self.glassRecords[row]) {
        [self activateGlassClip:self.glassRecords[row] action:action];
    }
    [self publishGlassPanel];
    [self scheduleIdleAppearance];
}

- (void)activateGlassClip:(NSDictionary *)record action:(NSString *)action {
    if ([action isEqualToString:@"播放／暂停"]) {
        if (self.transportButton.enabled) [self toggleTransport];
        return;
    }
    if ([action isEqualToString:@"循环"] && _looping && _repeatRange && !self.seeking &&
        [self.playingSavedClipID isEqual:record[@"id"]]) {
        [self toggleLoop];
        return;
    }
    if (![self canOperateOnSavedClip]) return;
    if ([action isEqualToString:@"跳始"]) [self goToSavedClip:record];
    else if ([action isEqualToString:@"后退"]) [self stepClip:record direction:-1];
    else if ([action isEqualToString:@"前进"]) [self stepClip:record direction:1];
    else if ([action isEqualToString:@"播放片段"]) [self playSavedClip:record repeat:NO];
    else if ([action isEqualToString:@"循环"]) [self playSavedClip:record repeat:YES];
    else if ([action isEqualToString:@"重命名"]) [self editClip:record];
    else if ([action isEqualToString:@"删除"]) [self confirmDeleteClip:record anchor:self.clipSearchButton];
}

- (UIView *)popoverAnchorFor:(UIView *)anchor rect:(CGRect *)rect {
    UIView *view = self.glassHost.viewIfLoaded;
    if (view.window && anchor.window == view.window) {
        *rect = [anchor convertRect:anchor.bounds toView:view];
        return view;
    }
    *rect = anchor.bounds;
    return anchor;
}

