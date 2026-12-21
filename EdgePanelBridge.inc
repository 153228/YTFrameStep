- (void)installEdgePanelIn:(UIViewController *)owner {
    if (@available(iOS 26.0, *)) {
        Class factory = NSClassFromString(@"YTEdgePanelBridge");
        if (!factory || !self.glassHost) return;
        NSData *layout = [NSData dataWithBytes:YTEdgePanelLayout length:sizeof(YTEdgePanelLayout)];
        __weak typeof(self) weakSelf = self;
        self.edgeBridge = [[factory alloc] initWithLayoutData:layout activate:^(NSString *action) {
            [weakSelf activateEdgeControl:action];
        }];
        UIViewController *host = [self.edgeBridge makeController];
        if (!host) { self.edgeBridge = nil; return; }
        self.edgePanelPresented = YES;
        [owner addChildViewController:host];
        host.view.backgroundColor = UIColor.clearColor;
        [self insertSubview:host.view belowSubview:self.wakeShield];
        [host didMoveToParentViewController:owner];
        self.edgeHost = host;
        self.glassHost.view.hidden = YES;
        [self note:@"panel renderer=SwiftUI edge layout v3"];
    }
}

- (void)toggleEdgePanel {
    if (!self.edgeBridge || _closing || _changingSize) return;
    if (self.showingClipPage) {
        self.edgePanelPresented = NO;
        [self hideClips];
        return;
    }
    if (self.edgePanelPresented) {
        [self note:@"edge panel dismissal requested"];
        __weak typeof(self) weakSelf = self;
        [self.edgeBridge dismissWithCompletion:^{
            YTTimeStepPanel *panel = weakSelf;
            if (!panel || panel->_closing) return;
            panel.edgePanelPresented = NO;
            [panel setNeedsLayout];
        }];
        return;
    }
    self.edgePanelPresented = YES;
    [self note:@"edge panel reopened"];
    [self panelTouchActive:YES];
    [self refresh];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self.edgeBridge reveal];
}

- (BOOL)canMarkEdgeEndAt:(double)clock {
    return isfinite(_originClock) && isfinite(clock) && clock - _originClock > ArrivalTolerance &&
        self.glassClipsReady && ![self hasRange];
}

- (void)markEdgeEnd {
    UIViewController *player = [self activePlayer];
    double clock = ReadTime(player, @"currentVideoMediaTime");
    if (!player || ![self canMarkEdgeEndAt:clock] ||
        ![self pauseBasisFor:player clock:clock playing:ReadFlag(player, @"isPlaying")]) return;
    [self note:[NSString stringWithFormat:@"draft end requested %.9f", clock]];
    double duration = NAN;
    double pts = [self pausedPicturePTSFor:player duration:&duration renderClock:NULL source:NULL diagnostics:YES];
    [self resetClipMarks];
    _firstMark = _originClock;
    _firstBookmarkPTS = _originPTS;
    _firstBookmarkDuration = _originFrameDuration;
    _firstClipCover = _edgeOriginCover;
    _lastMark = clock;
    _lastBookmarkPTS = pts;
    _lastBookmarkDuration = isfinite(pts) ? duration : NAN;
    _originClock = _originPTS = _originFrameDuration = NAN;
    _edgeOriginCover = nil;
    [self note:[NSString stringWithFormat:@"draft completed from origin %.9f to %.9f", _firstMark, _lastMark]];
    [self refresh];
}

- (void)publishEdgePanel {
    if (!self.edgeBridge || _closing) return;
    BOOL playing = _initialTransportSampling || ((YTPanelButton *)self.transportButton).showingActive;
    BOOL range = [self hasRange];
    double clock = ReadTime([self activePlayer], @"currentVideoMediaTime");
    BOOL origin = isfinite(_originClock);
    BOOL saved = _edgeSavedStart == _firstMark && _edgeSavedEnd == _lastMark;
    [self.edgeBridge updateWithState:@{
        @"phase": playing ? @"playing" : range ? @"completed" : @"paused",
        @"origin": @(origin), @"samplingTransport": @(_initialTransportSampling),
        @"saveFeedbackPending": @(_edgeSaveFeedbackPending && saved),
        @"enabled": @{
            @"back": @(self.back.enabled && !playing), @"transport": @(self.transportButton.enabled && !_initialTransportSampling),
            @"forward": @(self.forward.enabled && !playing),
            @"origin": @(self.originButton.enabled && !playing),
            @"mark": @(!playing && [self canMarkEdgeEndAt:clock]),
            @"jump": @(self.jumpStart.enabled), @"endpoint": @(self.endpointButton.enabled),
            @"save": @(self.save.enabled && !saved), @"clear": @(self.clear.enabled),
            @"playClip": @(self.playRangeOnce.enabled), @"loop": @(self.loop.enabled)
        }
    }];
}

- (void)activateEdgeControl:(NSString *)action {
    if (_closing || _changingSize || !self.window || self.showingClipPage || !self.edgePanelPresented) return;
    if ([action isEqualToString:@"close"]) {
        [self toggleEdgePanel];
        return;
    }
    if ([action isEqualToString:@"move"] || [action isEqualToString:@"swap"]) {
        [self note:[@"edge panel " stringByAppendingString:action]];
        return;
    }
    [self panelTouchActive:YES];
    if (![self activePlayer]) return;
    [self note:[@"edge action " stringByAppendingString:action]];
    if ([action isEqualToString:@"mark"]) [self markEdgeEnd];
    else if ([action isEqualToString:@"origin"] && self.originButton.enabled) [self toggleOrigin];
    else if ([action isEqualToString:@"transport"] && self.transportButton.enabled && !_initialTransportSampling) [self toggleTransport];
    else if ([action isEqualToString:@"back"] && self.back.enabled) [self stepBack];
    else if ([action isEqualToString:@"forward"] && self.forward.enabled) [self stepForward];
    else if ([action isEqualToString:@"jump"] && self.jumpStart.enabled) [self goStart];
    else if ([action isEqualToString:@"endpoint"] && self.endpointButton.enabled) [self updateMarkedEndpoint:(id)self.endpointButton];
    else if ([action isEqualToString:@"save"] && self.save.enabled &&
             !(_edgeSavedStart == _firstMark && _edgeSavedEnd == _lastMark)) [self saveClip];
    else if ([action isEqualToString:@"clear"] && self.clear.enabled) [self clearMarks];
    else if ([action isEqualToString:@"playClip"] && self.playRangeOnce.enabled) [self playRangeOnceTapped];
    else if ([action isEqualToString:@"loop"] && self.loop.enabled) [self toggleLoop];
    [self publishEdgePanel];
    [self scheduleIdleAppearance];
}
