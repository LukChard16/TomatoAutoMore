// TomatoAutoMore 1.9.16 — 番茄书封页「自动点更多 + 简介增强」注入插件
//
// 【功能】
//   ① 进入书籍首页自动弹「更多」（每个 VC 实例一次，回书首页不重弹）
//   ② 点简介正文行 /「更多」= 点「更多」（系统轻点手势，不误伤标签、不受侧滑影响）
//   ③ 简介弹窗自动撑高
//   ④ 标题左右显示 评分 / 字数（评分 0 → 16pt「暂无评分」；字数自适应 万/字）
//   ⑤ 分数下方显示点评文案（XX人点评 / 评分人数不足），点分数 / 点评 = 进评论区
//   ⑥ 万字下方显示状态字「日期 更新文案」，左对齐万字左边缘、紧贴其下；万字区整体左移给状态字腾右侧空间
//
// 【数据源】SSBookCoverStatisticsView.bookData：score / wordNumber / lastChapterUpdateTime
//
// 【人点评同步】1.9.12 起 hook SSBookCoverStatisticsView.setScoreDesc:，
//   原生写入「xx人点评」的同一帧立刻触发 TAMAddCommentLabel，与首页同源同帧，
//   删除人点评轮询（无缓存、无延迟重试、无补扫）。
//   1.9.13 修两条主路径的前置条件：keyWindow 判活 + 从 TAMAddStats 解耦。
//   1.9.14 修 setter 路径的数据源：日志证实 setScoreDesc: 作用在尚未上树的统计视图
//     （self.window == nil），从 window 扫 _scoreDesc ivar 只会读到老实例的占位值；
//     改为直接用 setter 参数 desc 判定并贴 label，不再绕道扫 ivar。
//   弹窗布局覆盖「数据先到、弹窗后开」；setter 覆盖「弹窗先开、数据后到」。
//   文案优先级：含「点评」>「评分人数不足」> 占位(本书书评)不显示。
//
// 【状态字同步】1.9.15 起 hook FQReaderSaaSBookDetailDataView.setSubtext: (0x108099664)，
//   原生写入「已完结 / 已连载xx天」的同一帧直接用参数 sub + bookData.lastChapterUpdateTime
//   贴状态字，删除状态字轮询（无缓存、无延迟重试、无补扫）。
//   日期 ← lastChapterUpdateTime（秒/毫秒自动判断）→ yyyy-MM-dd；
//   subtext 排除占位「本书书评」「人点评」「正在阅读」。
//   弹窗布局读一次当前值，覆盖「数据先到、弹窗后开」；setter 覆盖「弹窗先开、数据后到」。
//
// 【简介撑高】1.9.16 起取消 kTargetHKey 冻结，每次布局按 tv.contentSize.height
//   幂等重算、只增不减，消除网络波动导致量早了被永久裁断的问题。
//
// 【事件拦截】1.9.7 起删除 sendEvent 全局 hook，改用系统 UITapGestureRecognizer：
//   cancelsTouchesInView=NO 不吞原生触摸，侧滑/长按不误进正文飞滚（旧实现吞 Ended 破坏手势状态机）。
//
// 【事故防线】（删了会重演 1.6.3~1.6.5 事故）
//   · TAMSwizzle 安全 swizzle · TAMIsAbstractPanel 白名单 · @try/@catch

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static char kTappedKey;            // 每个书首页 VC 实例只自动弹一次
static char kIntroTapKey;          // 书封页简介 card 是否已挂轻点手势
static char kIntroTapHandlerKey;   // 轻点 handler（保活）
static char kDialogBusyKey;        // 撑高重入保护
static char kStatsAddedKey;        // 分数 label 是否已加
static char kWordAddedKey;         // 字数 label 是否已加
static char kWordLabelKey;         // 字数 label 引用（状态字左对齐定位用）
static char kCommentAddedKey;      // 人点评 label 是否已加
static char kStatusAddedKey;       // 状态字 label 是否已加
static char kScoreLabelKey;        // 分数 label 引用（人点评对齐用）
static char kTapHandlerKey;        // 点击 handler（保活）

// 安全 swizzle：只在目标类新增自己的方法槽，绝不改继承来的父类 Method。
static BOOL TAMSwizzle(Class cls, SEL sel, IMP imp, IMP *outOrig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    *outOrig = method_getImplementation(m);
    if (class_addMethod(cls, sel, imp, method_getTypeEncoding(m))) return YES;
    method_setImplementation(m, imp);
    return YES;
}

// 只认简介弹窗类，分卷下拉 SSReaderPopupView 等一律放行（1.6.5 事故防线）
static BOOL TAMIsAbstractPanel(UIView *v) {
    Class c = NSClassFromString(@"SSBookCover609AbstractView");
    return c && [v isKindOfClass:c];
}

static UIView *TAMFindView(UIView *root, BOOL (^pred)(UIView *)) {
    if (!root) return nil;
    if (pred(root)) return root;
    for (UIView *s in root.subviews) {
        UIView *f = TAMFindView(s, pred);
        if (f) return f;
    }
    return nil;
}

// ===================== ① 进入书籍首页自动弹更多 =====================
static void (*gOrigAppear)(id, SEL, BOOL);

// ===================== ⑤ 人点评：hook setScoreDesc: 同步触发 =====================
// 逆向确认：SSBookCoverStatisticsView.setScoreDesc: (IMP 0x10df0f28c) 是
// _scoreDesc (ivar 偏移 0x18) 全 App 唯一写入口，由 getInsertedStatisticsView:
// 经 objc_msgSend 调用；全 __TEXT 无任何其它代码写此 ivar。
static void (*gOrigSetScoreDesc)(id, SEL, NSString *);

// ===================== ⑥ 状态字：hook setSubtext: 同步触发 =====================
// 逆向确认：FQReaderSaaSBookDetailDataView.setSubtext: (IMP 0x108099664) 是
// 标准 @objc setter（selref 0x11c4b9ef8），书封页由 setupScoreView /
// setupWordCountViewUI: 经 objc_msgSend 调用。
static void (*gOrigSetSubtext)(id, SEL, NSString *);

// ===================== ② 点正文行 /「更多」= 点「更多」 =====================
// 系统 UITapGestureRecognizer 挂在书封页简介 card（SSBookCoverIntroductionView）上：
//   · 系统手势天然只在「轻点」触发，滑动/长按不触发 → 从根上消除侧滑误进正文刷章节的 bug；
//   · cancelsTouchesInView=NO，不吞原生触摸，不破坏任何原生手势状态机；
//   · action 触发时才动态找正文行 SSGrowLabel / 文本为「更多」的 label 并判坐标命中，
//     所以 label 异步创建也不受影响，标签按钮在矩形外不误伤。

@interface TAMIntroTap : NSObject
@property(nonatomic, weak) UIViewController *vc;
- (void)fire:(UITapGestureRecognizer *)g;
@end
@implementation TAMIntroTap
- (void)fire:(UITapGestureRecognizer *)g {
    UIView *card = g.view;
    if (!card) return;
    CGPoint pc = [g locationInView:card];
    Class growCls = NSClassFromString(@"SSGrowLabel");
    UIView *grow = TAMFindView(card, ^BOOL(UIView *x) {
        return growCls && [x isKindOfClass:growCls] && ((UILabel *)x).text.length >= 8;
    });
    UIView *more = TAMFindView(card, ^BOOL(UIView *x) {
        return [x isKindOfClass:[UILabel class]]
            && [((UILabel *)x).text isEqualToString:@"更多"];
    });
    BOOL hit = NO;
    if (grow) {
        CGPoint pg = [card convertPoint:pc toView:grow];
        hit = CGRectContainsPoint(CGRectInset(grow.bounds, 0, -3), pg);
    }
    if (!hit && more) {
        CGPoint pm = [card convertPoint:pc toView:more];
        hit = CGRectContainsPoint(CGRectInset(more.bounds, 0, -3), pm);
    }
    if (!hit) return;
    UIViewController *vc = self.vc;
    SEL sel = @selector(onClickMoreIntroduction);
    if (!vc || ![vc respondsToSelector:sel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type"
    void (*msg)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
#pragma clang diagnostic pop
    @try { msg(vc, sel); } @catch (NSException *e) {}
}
@end

static void TAMAttachIntroTap(UIView *root, UIViewController *vc) {
    if (!root) return;
    Class introCls = NSClassFromString(@"SSBookCoverIntroductionView");
    UIView *card = TAMFindView(root, ^BOOL(UIView *x) {
        return introCls && [x isKindOfClass:introCls];
    });
    if (!card || objc_getAssociatedObject(card, &kIntroTapKey)) return;
    objc_setAssociatedObject(card, &kIntroTapKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TAMIntroTap *h = [[TAMIntroTap alloc] init];
    h.vc = vc;
    objc_setAssociatedObject(card, &kIntroTapHandlerKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UITapGestureRecognizer *g = [[UITapGestureRecognizer alloc] initWithTarget:h action:@selector(fire:)];
    g.cancelsTouchesInView = NO;   // 不吞原生触摸，不破坏原生手势
    [card addGestureRecognizer:g];
}

static void TAMDidAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrigAppear) gOrigAppear(self, _cmd, animated);
    UIViewController *vc = (UIViewController *)self;
    // ② 每次出现都尝试给简介 card 挂轻点手势（内部按 card 去重，card 重建会自动重挂）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try { TAMAttachIntroTap(vc.view, vc); } @catch (NSException *e) {}
    });
    // ① 自动弹更多（每个 VC 实例一次）
    if (objc_getAssociatedObject(self, &kTappedKey)) return;
    objc_setAssociatedObject(self, &kTappedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            SEL sel = @selector(onClickMoreIntroduction);
            if (![self respondsToSelector:sel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type"
            void (*msg)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
#pragma clang diagnostic pop
            msg(self, sel);
        } @catch (NSException *e) {}
    });
}

// ===================== ④⑤ 评分 / 字数 / 人点评 / 状态字 =====================
// 布局：标题左=分数(可点)、右=字数(自适应)，分数下方=点评(可点)，万字下方=状态字(不可点)。
//   数字 20pt + 单位 12pt 灰；sizeToFit 按真实宽度定位；分数左距 32、万字右距 16（左右非对称，万字区左移给状态字留空间）。
// 功能/数据源/轮询规则见文件头。

// 点击处理器（新建的轻量类，不 hook 任何原生类；label 持有 handler 保活）
@interface TAMTapHandler : NSObject
@property (nonatomic, copy) void (^action)(void);
- (void)fire;
@end
@implementation TAMTapHandler
- (void)fire { if (self.action) self.action(); }
@end

// 打开评论区：① 先关「更多页」弹窗 → ② 再调 clickMoreAction。
static void TAMOpenComments(UIView *fromView) {
    @try {
        UIWindow *win = fromView.window ?: [UIApplication sharedApplication].keyWindow;
        if (!win) return;
        Class panelCls = NSClassFromString(@"SSBookCover609AbstractView");
        UIView *panel = nil;
        for (UIView *v = fromView; v; v = v.superview) {
            if (panelCls && [v isKindOfClass:panelCls]) { panel = v; break; }
        }
        if (!panel) {
            panel = TAMFindView(win, ^BOOL(UIView *x) {
                return panelCls && [x isKindOfClass:panelCls];
            });
        }
        SEL closeSel = NSSelectorFromString(@"onBackBtnClick");
        if (!panel || ![panel respondsToSelector:closeSel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type"
        void (*closeMsg)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
#pragma clang diagnostic pop
        closeMsg(panel, closeSel);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                Class cls = NSClassFromString(@"SSBookCoverBookCommentListView");
                if (!cls) return;
                UIView *list = TAMFindView(win, ^BOOL(UIView *x) {
                    return [x isKindOfClass:cls];
                });
                SEL sel = NSSelectorFromString(@"clickMoreAction");
                if (!list || ![list respondsToSelector:sel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type"
                void (*msg)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
#pragma clang diagnostic pop
                msg(list, sel);
            } @catch (NSException *e) {}
        });
    } @catch (NSException *e) {
    }
}

// 递归收集 window 子树里所有 cls 类型的实例
static void TAMCollectViews(UIView *root, Class cls, NSMutableArray *out) {
    if (!root) return;
    if ([root isKindOfClass:cls]) [out addObject:root];
    for (UIView *s in root.subviews) TAMCollectViews(s, cls, out);
}

// 取点评文案：直读 _scoreDesc ivar，三档优先级（见文件头）。
static NSString *TAMCommentText(UIWindow *win) {
    if (!win) return nil;
    Class cls = NSClassFromString(@"SSBookCoverStatisticsView");
    if (!cls) return nil;
    NSMutableArray *all = [NSMutableArray array];
    TAMCollectViews(win, cls, all);
    Ivar ivar = class_getInstanceVariable(cls, "_scoreDesc");
    if (!ivar) return nil;
    NSString *insufficient = nil;
    for (UIView *v in all) {
        id raw = object_getIvar(v, ivar);
        NSString *s = [raw isKindOfClass:[NSString class]] ? (NSString *)raw : nil;
        if (!s.length) continue;
        if ([s rangeOfString:@"点评"].location != NSNotFound) return s;
        if ([s rangeOfString:@"评分人数不足"].location != NSNotFound && !insufficient) insufficient = s;
    }
    return insufficient;
}

// 状态字 subtext 有效性判定（排除占位）
static NSString *TAMValidStatusSubtext(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || !s.length) return nil;
    if ([s rangeOfString:@"本书书评"].location != NSNotFound) return nil;
    if ([s rangeOfString:@"人点评"].location != NSNotFound) return nil;
    if ([s rangeOfString:@"正在阅读"].location != NSNotFound) return nil;
    return s;
}

// 状态字 subtext：读 window 上 FQReaderSaaSBookDetailDataView._subtext（ivar 优先、KVC 兜底）
static NSString *TAMStatusSubtext(UIWindow *win) {
    if (!win) return nil;
    @try {
        Class detailCls = NSClassFromString(@"FQReaderSaaSBookDetailDataView");
        if (!detailCls) return nil;
        NSMutableArray *all = [NSMutableArray array];
        TAMCollectViews(win, detailCls, all);
        Ivar ivar = class_getInstanceVariable(detailCls, "_subtext");
        for (UIView *v in all) {
            NSString *s = nil;
            if (ivar) {
                id raw = object_getIvar(v, ivar);
                s = [raw isKindOfClass:[NSString class]] ? (NSString *)raw : nil;
            }
            if (!s.length) {
                id raw = [v valueForKey:@"subtext"];
                s = [raw isKindOfClass:[NSString class]] ? (NSString *)raw : nil;
            }
            NSString *valid = TAMValidStatusSubtext(s);
            if (valid) return valid;
        }
    } @catch (NSException *e) {}
    return nil;
}

// 状态字日期：SSBookCoverStatisticsView.bookData.lastChapterUpdateTime → yyyy-MM-dd
static NSString *TAMStatusDate(UIWindow *win) {
    if (!win) return nil;
    @try {
        Class statCls = NSClassFromString(@"SSBookCoverStatisticsView");
        UIView *stat = statCls ? TAMFindView(win, ^BOOL(UIView *x) {
            return [x isKindOfClass:statCls];
        }) : nil;
        id bookData = stat ? [stat valueForKey:@"bookData"] : nil;
        double ts = [[bookData valueForKey:@"lastChapterUpdateTime"] doubleValue];
        if (ts <= 0) return nil;
        if (ts > 1e12) ts /= 1000.0;   // 毫秒 → 秒
        NSDateFormatter *f = [[NSDateFormatter alloc] init];
        f.dateFormat = @"yyyy-MM-dd";
        return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
    } @catch (NSException *e) {
        return nil;
    }
}

// 弹窗布局路径：日期 + subtext 两者都要就绪
static NSString *TAMStatusText(UIWindow *win) {
    NSString *sub = TAMStatusSubtext(win);
    NSString *date = TAMStatusDate(win);
    if (!sub.length || !date.length) return nil;
    return [NSString stringWithFormat:@"%@ %@", date, sub];
}

// 给 label 挂轻点手势；weak 捕获避免 handler↔label 循环引用
static void TAMMakeTappable(UILabel *label) {
    label.userInteractionEnabled = YES;
    TAMTapHandler *h = [[TAMTapHandler alloc] init];
    __weak UILabel *weak = label;
    h.action = ^{ TAMOpenComments(weak); };
    objc_setAssociatedObject(label, &kTapHandlerKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UITapGestureRecognizer *g = [[UITapGestureRecognizer alloc] initWithTarget:h action:@selector(fire)];
    [label addGestureRecognizer:g];
}

// 加人点评 label（贴分数正下方，可点进评论区）；已加或成功返回 YES，读不到返回 NO。
// 直接接收文案，供 setter 路径使用（1.9.14：不绕道从 window 扫 ivar）。
static BOOL TAMAddCommentLabelWithText(UIView *panel, NSString *subtext) {
    if (!panel || !subtext.length) return NO;
    if (objc_getAssociatedObject(panel, &kCommentAddedKey)) return YES;
    @try {
        UILabel *title = (UILabel *)TAMFindView(panel, ^BOOL(UIView *x) {
            return [x isKindOfClass:[UILabel class]]
                && [((UILabel *)x).text isEqualToString:@"书籍简介"];
        });
        if (!title) return NO;
        objc_setAssociatedObject(panel, &kCommentAddedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIFont *unitFont = [UIFont systemFontOfSize:12];
        UIColor *unitColor = [UIColor grayColor];
        NSString *withArrow = [subtext stringByAppendingString:@" >"];
        UILabel *commentL = [[UILabel alloc] init];
        commentL.attributedText = [[NSAttributedString alloc] initWithString:withArrow
            attributes:@{NSFontAttributeName:unitFont, NSForegroundColorAttributeName:unitColor}];
        [commentL sizeToFit];
        UILabel *scoreL = objc_getAssociatedObject(panel, &kScoreLabelKey);
        CGFloat cx = scoreL ? CGRectGetMidX(scoreL.frame) : CGRectGetMinX(title.frame) - 32;
        CGFloat cy = scoreL ? CGRectGetMaxY(scoreL.frame) + 6 : CGRectGetMidY(title.frame) + 26;
        commentL.center = CGPointMake(cx, cy);
        TAMMakeTappable(commentL);
        UIView *host = title.superview ?: panel;
        [host addSubview:commentL];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// 弹窗布局路径：从 window 上的统计视图读 _scoreDesc
static BOOL TAMAddCommentLabel(UIView *panel) {
    if (!panel || objc_getAssociatedObject(panel, &kCommentAddedKey)) return YES;
    return TAMAddCommentLabelWithText(panel, TAMCommentText(panel.window));
}

// hook SSBookCoverStatisticsView.setScoreDesc:：
//   先调原 IMP 保证原生渲染，再判断当前 window 上是否有更多页弹窗；
//   有则立刻补人点评 label。无缓存、无延迟重试、无轮询补扫。
//   1.9.14：日志证实 self.window == nil，从 window 扫 _scoreDesc 只会读到老实例的占位值，
//   直接用参数 desc 判定并贴 label。
static void TAMSetScoreDesc(id self, SEL _cmd, NSString *desc) {
    if (gOrigSetScoreDesc) gOrigSetScoreDesc(self, _cmd, desc);
    @try {
        NSString *text = [desc isKindOfClass:[NSString class]] ? desc : nil;
        if (!text.length) return;
        if ([text rangeOfString:@"点评"].location == NSNotFound
            && [text rangeOfString:@"评分人数不足"].location == NSNotFound) return;
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (!win) return;
        Class panelCls = NSClassFromString(@"SSBookCover609AbstractView");
        if (!panelCls) return;
        UIView *panel = TAMFindView(win, ^BOOL(UIView *x) {
            return [x isKindOfClass:panelCls];
        });
        if (panel) TAMAddCommentLabelWithText(panel, text);
    } @catch (NSException *e) {
    }
}

// 加状态字 label（左对齐万字左边缘、紧贴其下，不可点）；直接接收拼好的文案（1.9.15）
static BOOL TAMAddStatusLabelWithText(UIView *panel, NSString *text) {
    if (!panel || !text.length) return NO;
    if (objc_getAssociatedObject(panel, &kStatusAddedKey)) return YES;
    UILabel *wordL = objc_getAssociatedObject(panel, &kWordLabelKey);
    if (!wordL) return NO;
    @try {
        objc_setAssociatedObject(panel, &kStatusAddedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UILabel *statusL = [[UILabel alloc] init];
        statusL.attributedText = [[NSAttributedString alloc] initWithString:text
            attributes:@{NSFontAttributeName:[UIFont systemFontOfSize:12],
                         NSForegroundColorAttributeName:[UIColor grayColor]}];
        [statusL sizeToFit];
        // 左对齐万字左边缘；垂直中心贴万字底部 +6（跟人点评一样紧贴）
        statusL.center = CGPointMake(CGRectGetMinX(wordL.frame) + CGRectGetWidth(statusL.bounds)/2,
                                     CGRectGetMaxY(wordL.frame) + 6);
        UIView *host = wordL.superview ?: panel;
        [host addSubview:statusL];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// 弹窗布局路径
static BOOL TAMAddStatusLabel(UIView *panel) {
    if (!panel || objc_getAssociatedObject(panel, &kStatusAddedKey)) return YES;
    return TAMAddStatusLabelWithText(panel, TAMStatusText(panel.window));
}

// hook FQReaderSaaSBookDetailDataView.setSubtext:：
//   直接用参数 sub + bookData.lastChapterUpdateTime 拼状态字，与首页原生同帧。
//   无缓存、无延迟重试、无轮询补扫。
static void TAMSetSubtext(id self, SEL _cmd, NSString *sub) {
    if (gOrigSetSubtext) gOrigSetSubtext(self, _cmd, sub);
    @try {
        NSString *valid = TAMValidStatusSubtext(sub);
        if (!valid.length) return;
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        NSString *date = TAMStatusDate(win);
        if (!date.length) return;
        Class panelCls = NSClassFromString(@"SSBookCover609AbstractView");
        if (!panelCls) return;
        UIView *panel = TAMFindView(win, ^BOOL(UIView *x) {
            return [x isKindOfClass:panelCls];
        });
        if (panel) TAMAddStatusLabelWithText(panel, [NSString stringWithFormat:@"%@ %@", date, valid]);
    } @catch (NSException *e) {
    }
}

static void TAMAddStats(UIView *panel) {
    if (!panel) return;
    @try {
        Class titleCls = [UILabel class];
        Class statCls = NSClassFromString(@"SSBookCoverStatisticsView");
        if (!statCls) return;
        UIView *stat = TAMFindView(panel.window, ^BOOL(UIView *x) {
            return [x isKindOfClass:statCls];
        });
        id bookData = stat ? [stat valueForKey:@"bookData"] : nil;
        NSString *score = [bookData valueForKey:@"score"];
        NSNumber *wordNum = [bookData valueForKey:@"wordNumber"];
        if (!score || !wordNum) return;
        UILabel *title = (UILabel *)TAMFindView(panel, ^BOOL(UIView *x) {
            return [x isKindOfClass:titleCls]
                && [((UILabel *)x).text isEqualToString:@"书籍简介"];
        });
        if (!title) return;

        UIColor *numColor = title.textColor ?: [UIColor darkTextColor];
        UIColor *unitColor = [UIColor grayColor];
        UIFont *numFont = [UIFont boldSystemFontOfSize:20];
        UIFont *unitFont = [UIFont systemFontOfSize:12];
        UIView *host = title.superview ?: panel;
        CGFloat scoreGap = 32;   // 分数贴标题左（不动）
        CGFloat wordGap = 16;    // 万字贴标题右（左移，给下方较长的状态字腾出右侧空间）

        // 3) 分数（可点进评论区）：score<=0 显示「暂无评分」
        if (!objc_getAssociatedObject(panel, &kStatsAddedKey)) {
            objc_setAssociatedObject(panel, &kStatsAddedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UILabel *scoreL = [[UILabel alloc] init];
            if (score.doubleValue <= 0) {
                UIFont *naFont = [UIFont boldSystemFontOfSize:16];
                scoreL.attributedText = [[NSAttributedString alloc] initWithString:@"暂无评分"
                    attributes:@{NSFontAttributeName:naFont, NSForegroundColorAttributeName:numColor}];
            } else {
                NSMutableAttributedString *sas = [[NSMutableAttributedString alloc] init];
                [sas appendAttributedString:[[NSAttributedString alloc] initWithString:score
                    attributes:@{NSFontAttributeName:numFont, NSForegroundColorAttributeName:numColor}]];
                [sas appendAttributedString:[[NSAttributedString alloc] initWithString:@"分"
                    attributes:@{NSFontAttributeName:unitFont, NSForegroundColorAttributeName:unitColor}]];
                scoreL.attributedText = sas;
            }
            [scoreL sizeToFit];
            scoreL.center = CGPointMake(CGRectGetMinX(title.frame) - scoreGap - CGRectGetWidth(scoreL.bounds)/2,
                                        CGRectGetMidY(title.frame));
            TAMMakeTappable(scoreL);
            objc_setAssociatedObject(panel, &kScoreLabelKey, scoreL, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [host addSubview:scoreL];
        }

        // 4) 字数：自适应单位（不可点），数字恒默认深色；存引用供状态字定位
        if (!objc_getAssociatedObject(panel, &kWordAddedKey)) {
            objc_setAssociatedObject(panel, &kWordAddedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            NSUInteger w = wordNum.unsignedIntegerValue;
            NSString *wordText, *wordUnit;
            if (w >= 10000 && w % 10000 == 0) {
                wordText = [NSString stringWithFormat:@"%lu", (unsigned long)(w / 10000)];
                wordUnit = @"万字";
            } else if (w >= 10000) {
                wordText = [NSString stringWithFormat:@"%.1f", w / 10000.0];
                wordUnit = @"万字";
            } else {
                wordText = [NSString stringWithFormat:@"%lu", (unsigned long)w];
                wordUnit = @"字";
            }
            UILabel *wordL = [[UILabel alloc] init];
            NSMutableAttributedString *was = [[NSMutableAttributedString alloc] init];
            [was appendAttributedString:[[NSAttributedString alloc] initWithString:wordText
                attributes:@{NSFontAttributeName:numFont, NSForegroundColorAttributeName:numColor}]];
            [was appendAttributedString:[[NSAttributedString alloc] initWithString:wordUnit
                attributes:@{NSFontAttributeName:unitFont, NSForegroundColorAttributeName:unitColor}]];
            wordL.attributedText = was;
            [wordL sizeToFit];
            wordL.center = CGPointMake(CGRectGetMaxX(title.frame) + wordGap + CGRectGetWidth(wordL.bounds)/2,
                                       CGRectGetMidY(title.frame));
            [host addSubview:wordL];
            objc_setAssociatedObject(panel, &kWordLabelKey, wordL, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        // 5) 人点评已解耦到 setFrame:/layoutSubviews 独立调用（1.9.13）。
        //    状态字：布局读一次当前值；数据后到由 setSubtext: hook 同帧触发（1.9.15）。
        TAMAddStatusLabel(panel);
    } @catch (NSException *e) {
    }
}

// ===================== ③ 简介弹窗撑高 =====================
static const CGFloat kInset = 60.0;
static void (*gOrigSetFrame)(id, SEL, CGRect);
static void (*gOrigLayout)(id, SEL);

static void TAMExpand(UIView *panel) {
    if (objc_getAssociatedObject(panel, &kDialogBusyKey)) return;
    objc_setAssociatedObject(panel, &kDialogBusyKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @try {
        UITableView *tv = nil;
        for (UIView *s in panel.subviews) {
            if ([s isKindOfClass:[UITableView class]]) { tv = (UITableView *)s; break; }
        }
        if (!tv || !panel.superview) return;
        CGFloat supH = CGRectGetHeight(panel.superview.bounds);
        if (supH <= 0) return;
        CGFloat top = CGRectGetMinY(tv.frame);
        if (top <= 0 || top > supH) return;
        // 1.9.16：不再冻结目标高度。每次布局按当前真实 contentSize 幂等重算，
        //   只在 H 大于当前高度时增高（只增不减），网络波动量早了也能随内容补齐长高。
        CGFloat contentH = tv.contentSize.height;
        if (contentH <= 0) return;
        CGFloat H = MIN(top + contentH + kInset, supH - 40);
        if (H <= CGRectGetHeight(panel.bounds) + 1) return;
        CGRect b = panel.bounds; b.size.height = H; panel.bounds = b;
        CGPoint c = panel.center; c.y = supH - H / 2; panel.center = c;
        CGRect tf = tv.frame; tf.size.height = H - top; tv.frame = tf;
        tv.contentInset = UIEdgeInsetsMake(0, 0, kInset, 0);
    } @catch (NSException *e) {
    } @finally {
        objc_setAssociatedObject(panel, &kDialogBusyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void TAMSetFrame(id self, SEL _cmd, CGRect f) {
    if (!TAMIsAbstractPanel((UIView *)self)) {
        if (gOrigSetFrame) gOrigSetFrame(self, _cmd, f);
        return;
    }
    if (gOrigSetFrame) gOrigSetFrame(self, _cmd, f);
    TAMAddStats((UIView *)self);
    TAMAddCommentLabel((UIView *)self);
    TAMExpand((UIView *)self);
}

static void TAMLayout(id self, SEL _cmd) {
    if (!TAMIsAbstractPanel((UIView *)self)) {
        if (gOrigLayout) gOrigLayout(self, _cmd);
        return;
    }
    if (gOrigLayout) gOrigLayout(self, _cmd);
    TAMAddStats((UIView *)self);
    TAMAddCommentLabel((UIView *)self);
    TAMExpand((UIView *)self);
}

// ===================== 入口 =====================
__attribute__((constructor))
static void TAMInit(void) {
    if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.dragon.read"]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        IMP o = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type"
        Class cover = NSClassFromString(@"FQReaderCoverMainContentViewController");
        if (cover && TAMSwizzle(cover, @selector(viewDidAppear:), (IMP)TAMDidAppear, &o))
            gOrigAppear = (void (*)(id, SEL, BOOL))o;
        o = NULL;
        Class panel = NSClassFromString(@"SSBookCover609AbstractView");
        if (panel) {
            if (TAMSwizzle(panel, @selector(setFrame:), (IMP)TAMSetFrame, &o))
                gOrigSetFrame = (void (*)(id, SEL, CGRect))o;
            o = NULL;
            if (TAMSwizzle(panel, @selector(layoutSubviews), (IMP)TAMLayout, &o))
                gOrigLayout = (void (*)(id, SEL))o;
        }
        o = NULL;
        Class statCls = NSClassFromString(@"SSBookCoverStatisticsView");
        if (statCls && TAMSwizzle(statCls, @selector(setScoreDesc:), (IMP)TAMSetScoreDesc, &o))
            gOrigSetScoreDesc = (void (*)(id, SEL, NSString *))o;
        o = NULL;
        Class detailCls = NSClassFromString(@"FQReaderSaaSBookDetailDataView");
        if (detailCls && TAMSwizzle(detailCls, @selector(setSubtext:), (IMP)TAMSetSubtext, &o))
            gOrigSetSubtext = (void (*)(id, SEL, NSString *))o;
#pragma clang diagnostic pop
    });
}
