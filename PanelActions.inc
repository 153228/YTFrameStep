static void PanelActionSuccess(YTPanelButton *button) {
    if (!button) return;
    NSString *base = button.stateSymbols.firstObject ?: button.fallbackSymbol;
    NSDictionary *choice = button.symbolChoices[@"completed"];
    double speed = Number(choice[@"speed"],1.4,0.1,4);
    if ([button.glyph respondsToSelector:@selector(removeAllSymbolEffects)]) [button.glyph removeAllSymbolEffects];
    const EffectSpec *transition = EffectNamed(@"replace.magic");
    NSUInteger generation = ++button.feedbackGeneration;
    if (UIAccessibilityIsReduceMotionEnabled() ||
        !ApplyPanelSymbolReplacement(button,@"checkmark.circle.fill",NO,transition,@"default",speed)) {
        [button setSymbolName:@"checkmark.circle.fill"];
    }
    __weak YTPanelButton *weakButton = button;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,650*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
        YTPanelButton *target = weakButton;
        if (!target || target.feedbackGeneration != generation) return;
        target.feedbackGeneration = 0;
        if (UIAccessibilityIsReduceMotionEnabled() ||
            !ApplyPanelSymbolReplacement(target,base,NO,transition,@"default",speed)) [target setSymbolName:base];
    });
}

- (UIViewController *)panelPresenter {
    UIViewController *host = (self.window ?: self.captureWindow).rootViewController;
    while (host.presentedViewController) host = host.presentedViewController;
    return host;
}

- (void)showEndpointMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"更新片段端点"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self present:alert anchor:self.endpointButton];
}
- (BOOL)canUpdateEndpointAt:(double)clock {
    if (!isfinite(clock) || !isfinite(_firstMark)) return NO;
    if (fabs(clock - _firstMark) <= ArrivalTolerance || fabs(clock - [self replayStart]) <= ArrivalTolerance) return NO;
    return !isfinite(_lastMark) ||
        (fabs(clock - _lastMark) > ArrivalTolerance && fabs(clock - [self replayEnd]) > ArrivalTolerance);
}

- (void)updateMarkedEndpoint:(YTPanelButton *)button {
    UIViewController *player = [self activePlayer];
    double clock = ReadTime(player, @"currentVideoMediaTime");
    [self note:[NSString stringWithFormat:@"endpoint tap current=%.7f start=%.7f end=%.7f",clock,_firstMark,_lastMark]];
    if (!self.endpointButton.enabled || ![self canUpdateEndpointAt:clock]) return;
    int transport = [self nativeTransportState:player];
    BOOL paused = transport == 0 || (transport < 0 && [self pauseBasisFor:player clock:clock playing:-1]);
    if (!player || !isfinite(clock) || !paused || self.seeking) {
        [self showEndpointMessage:@"请先暂停视频，再更新端点。"];
        return;
    }
    BOOL inside = isfinite(_lastMark) && clock > _firstMark && clock < _lastMark;
    double duration = NAN, renderClock = NAN;
    NSString *source;
    double pts = [self pausedPicturePTSFor:player duration:&duration renderClock:&renderClock source:&source diagnostics:YES];
    double previousStart = _firstMark, previousEnd = _lastMark;
    NSUInteger seekToken = self.seekToken;
    __weak typeof(self) weakSelf = self;
    __weak YTPanelButton *weakButton = button;
    void (^apply)(BOOL) = ^(BOOL start) {
        YTTimeStepPanel *panel = weakSelf;
        if (!panel || [panel activePlayer] != player || panel.seeking || panel.seekToken != seekToken ||
            panel->_firstMark != previousStart ||
            (isfinite(previousEnd) ? panel->_lastMark != previousEnd : isfinite(panel->_lastMark))) return;
        if (inside) {
            double now = ReadTime(player, @"currentVideoMediaTime");
            if ([panel nativeTransportState:player] == 1 || ![panel canUpdateEndpointAt:now] || fabs(now - clock) > 0.05) {
                [panel showEndpointMessage:@"播放位置已变化。请重新选择端点。"];
                return;
            }
        }
        if (start) {
            panel->_firstMark = clock;
            panel->_firstBookmarkPTS = pts;
            panel->_firstBookmarkDuration = isfinite(pts) ? duration : NAN;
            panel->_firstBookmarkImage = nil;
            panel->_firstBookmarkNumber = -1;
            panel->_firstClipCover = ClipCoverImage(panel.playerView);
        } else {
            panel->_lastMark = clock;
            panel->_lastBookmarkPTS = pts;
            panel->_lastBookmarkDuration = isfinite(pts) ? duration : NAN;
            panel->_lastBookmarkImage = nil;
            panel->_lastBookmarkNumber = -1;
        }
        panel->_undoMarkClock = NAN;
        [panel note:[NSString stringWithFormat:@"endpoint updated %@ at %.7f", start ? @"start" : @"end", clock]];
        [panel refresh];
        if (panel.edgeBridge) [panel.edgeBridge showSuccess:@"endpoint"];
        else PanelActionSuccess(weakButton);
    };
    if (!inside) { apply(!isfinite(_lastMark) || clock < _firstMark); return; }
    UIViewController *presenter = [self panelPresenter];
    if (!presenter.viewIfLoaded.window || presenter.isBeingDismissed) {
        [self note:@"endpoint menu presenter unavailable"];
        return;
    }
    if (self.edgeBridge && !self.showingClipPage) {
        [self.edgeBridge requestEndpointChoice:apply];
    } else if (self.glassBridge) {
        [self.glassBridge requestEndpointChoice:apply];
    } else {
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"更新片段端点"
            message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"设为起点" style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) { apply(YES); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"设为终点" style:UIAlertActionStyleDefault
            handler:^(__unused UIAlertAction *action) { apply(NO); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self present:sheet anchor:button];
    }
}
