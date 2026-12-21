@interface YTClipSwipeRow : UIView <UIGestureRecognizerDelegate>
@property(nonatomic,strong) UIView *content;
@property(nonatomic,copy) NSArray<UIButton *> *actions;
@end

@implementation YTClipSwipeRow {
    CGFloat _gestureStart;
}
- (void)installSwipe {
    self.clipsToBounds = YES;
    UIPanGestureRecognizer *gesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)];
    gesture.delegate = self;
    [self addGestureRecognizer:gesture];
    [self setReveal:0];
}
- (BOOL)gestureRecognizerShouldBegin:(UIPanGestureRecognizer *)gesture {
    CGPoint velocity = [gesture velocityInView:self];
    return fabs(velocity.x) > fabs(velocity.y) && (velocity.x < 0 || self.content.transform.tx < 0);
}
- (void)setReveal:(CGFloat)width {
    self.content.transform = CGAffineTransformMakeTranslation(-width,0);
    for (UIButton *action in self.actions) {
        CGFloat progress = MIN(1,width/88);
        action.alpha = MIN(1,progress*2);
        CGFloat scale = 0.65 + 0.35*progress;
        action.transform = CGAffineTransformMakeScale(scale,scale);
        action.userInteractionEnabled = width >= 80;
        action.accessibilityElementsHidden = width < 80;
    }
}
- (void)closeSwipe {
    if (fabs(self.content.transform.tx) < 0.1) return;
    [UIView animateWithDuration:0.16 animations:^{ [self setReveal:0]; }];
}
- (void)pan:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _gestureStart = -self.content.transform.tx;
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        [self setReveal:MIN(88,MAX(0,_gestureStart-[gesture translationInView:self].x))];
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        CGFloat end = gesture.state == UIGestureRecognizerStateEnded && self.content.transform.tx < -35 ? 88 : 0;
        [UIView animateWithDuration:0.16 animations:^{ [self setReveal:end]; }];
    }
}
@end

static UIButton *ClipSwipeButton(NSString *symbol, NSString *label, UIColor *color) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.accessibilityLabel = label;
    button.backgroundColor = color;
    button.layer.cornerRadius = 19;
    return button;
}

