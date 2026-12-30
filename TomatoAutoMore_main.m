// TomatoAutoMore 1.9.7 — 重构：删除 sendEvent 全局拦截，改用系统轻点手势；状态字改「日期 + 更新文案」
// 本版改动：
//   ① 删除整个 sendEvent hook + 4 个 kTouch*Key + 时间/位移/moved/view 全部判定（约 50 行）。
//      1.9.5/1.9.6 一直在滑动判定上打补丁，真机日志证明 bug 手势根本没被拦截（起点 x<24 直接放行），
//      病根是「吞掉 Ended 事件」破坏了原生手势状态机。改为给书封页简介 card 挂系统 UITapGestureRecognizer：
//      轻点落在正文行/更多才触发，滑动/长按由系统自动过滤，且 cancelsTouchesInView=NO 不吞任何事件。
//   ② 万字下方状态字：删除 createStatus→完结/连载/断更/未知 整套映射（全作废），
//      改为「日期 + 空格 + subtext」：subtext 取 FQReaderSaaSBookDetailDataView 的 _subtext（ivar 优先、
//      property 兜底、排除「本书书评」占位），日期取 bookData.lastChapterUpdateTime → yyyy-MM-dd。
//      左对齐万字左边缘；跟人点评同一套每秒轮询（读到为止、弹窗消失即停）。
//
// 七个功能：
//   ① 进入书籍首页自动弹「更多」
//   ② 点简介正文行 /「更多」= 点「更多」（系统轻点手势，不误伤标签、不受滑动影响）
//   ③ 简介弹窗自动撑高
//   ④ 弹窗「书籍简介」标题左右显示 评分 / 字数；评分 0 显示「暂无评分」
//   ⑤ 分数下方显示点评文案（XX人点评 / 评分人数不足），点分数 / 点评 = 打开评论区
//   ⑥ 万字下方显示「日期 更新文案」（如 2026-12-18 连载更新110天），左对齐万字
//   ⑦ 字数自适应单位（万/个），万字数字恒默认深色
//
// 保留的事故防线（不是废物，删了会重演 1.6.3~1.6.5 事故）：
//   · TAMSwizzle 安全 swizzle（1.6.4 污染 UIView）
//   · TAMIsAbstractPanel 白名单（1.6.5 分卷框误伤）
//   · @try/@catch（1.6.3 闪退）

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static char kTappedKey;            // 每个书首页 VC 实例只自动弹一次
static char kIntroTapKey;          // 书封页简介 card 是否已挂轻点手势
static char kIntroTapHandlerKey;   // 轻点 handler（保活）
static char kDialogBusyKey;        // 撑高重入保护
static char kTargetHKey;           // 冻结的目标高度
static char kStatsAddedKey;        // 分数 label 是否已加
static char kWordAddedKey;         // 字数 label 是否已加
static char kWordLabelKey;         // 字数 label 引用（状态字左对齐定位用）
static char kCommentAddedKey;      // 人点评 label 是否已加
static char kStatusAddedKey;       // 状态字 label 是否已加
static char kStatsTimerKey;        // 人点评 + 状态字共用的每秒轮询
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
// 数据源：
//   SSBookCoverStatisticsView.bookData (FQReaderCoverBookData):
//     score="8.0"、wordNumber=595232、lastChapterUpdateTime=时间戳
//   SSBookCoverStatisticsView._scoreDesc = "1062人点评"（含「评分人数不足」，直读 ivar）
//   FQReaderSaaSBookDetailDataView._subtext = "连载更新110天" 等更新文案（ivar 优先、property 兜底）
// 布局：标题「书籍简介」左=分数(可点)、右=字数(自适应)、分数下方=点评(可点)、万字下方=状态字(不可点)。
//   数字 20pt + 单位 12pt 灰；sizeToFit 按真实宽度定位；gap=32 左右对称、垂直居中。
// 评分：score 为 0 / 空 → 显示「暂无评分」（16pt 深色字，不加「分」）。
// 字数自适应：≥1万走万字（整万去掉 .0），<1万直接整数+「字」；万字数字恒默认深色。
// 状态字：日期(lastChapterUpdateTime→yyyy-MM-dd) + 空格 + subtext 更新文案；12pt 灰字，左对齐万字左边缘。
// 评论入口：点分数 / 点评 → 先关弹窗 onBackBtnClick → 再找 SSBookCoverBookCommentListView 调 clickMoreAction。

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

// 取点评文案：SSBookCoverStatisticsView 的 ivar _scoreDesc，直读绕过 getter。
// 三档优先级：含「点评」真值 >「评分人数不足」> 占位不显示。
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

// 状态字文案：「日期 + 空格 + subtext」。
//   subtext：FQReaderSaaSBookDetailDataView，直读 ivar _subtext 优先、property/KVC 兜底，
//            排除「本书书评」占位与「人点评」；
//   日期：bookData.lastChapterUpdateTime 时间戳（秒/毫秒自动判断）→ yyyy-MM-dd（系统时区）。
static NSString *TAMStatusText(UIWindow *win) {
    if (!win) return nil;
    @try {
        NSString *sub = nil;
        Class detailCls = NSClassFromString(@"FQReaderSaaSBookDetailDataView");
        if (detailCls) {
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
                if (s.length
                    && [s rangeOfString:@"本书书评"].location == NSNotFound
                    && [s rangeOfString:@"人点评"].location == NSNotFound) {
                    sub = s;
                    break;
                }
            }
        }
        if (!sub.length) return nil;
        Class statCls = NSClassFromString(@"SSBookCoverStatisticsView");
        UIView *stat = statCls ? TAMFindView(win, ^BOOL(UIView *x) {
            return [x isKindOfClass:statCls];
        }) : nil;
        id bookData = stat ? [stat valueForKey:@"bookData"] : nil;
        double ts = [[bookData valueForKey:@"lastChapterUpdateTime"] doubleValue];
        NSString *date = nil;
        if (ts > 0) {
            if (ts > 1e12) ts /= 1000.0;   // 毫秒 → 秒
            NSDateFormatter *f = [[NSDateFormatter alloc] init];
            f.dateFormat = @"yyyy-MM-dd";
            date = [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
        }
        return date.length ? [NSString stringWithFormat:@"%@ %@", date, sub] : sub;
    } @catch (NSException *e) {
        return nil;
    }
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
static BOOL TAMAddCommentLabel(UIView *panel) {
    if (!panel || objc_getAssociatedObject(panel, &kCommentAddedKey)) return YES;
    NSString *subtext = TAMCommentText(panel.window);
    if (!subtext.length) return NO;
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

// 加状态字 label（贴万字正下方，左对齐万字左边缘，不可点）；已加或成功返回 YES，读不到返回 NO。
static BOOL TAMAddStatusLabel(UIView *panel) {
    if (!panel || objc_getAssociatedObject(panel, &kStatusAddedKey)) return YES;
    UILabel *wordL = objc_getAssociatedObject(panel, &kWordLabelKey);
    if (!wordL) return NO;
    NSString *text = TAMStatusText(panel.window);
    if (!text.length) return NO;
    @try {
        objc_setAssociatedObject(panel, &kStatusAddedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UILabel *statusL = [[UILabel alloc] init];
        statusL.attributedText = [[NSAttributedString alloc] initWithString:text
            attributes:@{NSFontAttributeName:[UIFont systemFontOfSize:12],
                         NSForegroundColorAttributeName:[UIColor grayColor]}];
        [statusL sizeToFit];
        CGRect sf = statusL.frame;
        sf.origin.x = CGRectGetMinX(wordL.frame);          // 左对齐万字左边缘
        sf.origin.y = CGRectGetMaxY(wordL.frame) + 6;
        statusL.frame = sf;
        UIView *host = wordL.superview ?: panel;
        [host addSubview:statusL];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// 人点评 + 状态字共用的每秒轮询：都读到就停表；弹窗关闭（不在 window）即停。weak 引用不持有弹窗。
static void TAMWatchStats(UIView *panel) {
    if (!panel || objc_getAssociatedObject(panel, &kStatsTimerKey)) return;
    __weak UIView *weakPanel = panel;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        UIView *p = weakPanel;
        if (!p || !p.window) {
            [t invalidate];
            return;
        }
        BOOL commentDone = TAMAddCommentLabel(p);
        BOOL statusDone  = TAMAddStatusLabel(p);
        if (commentDone && statusDone) [t invalidate];
    }];
    objc_setAssociatedObject(panel, &kStatsTimerKey, timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
        CGFloat gap = 32;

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
            scoreL.center = CGPointMake(CGRectGetMinX(title.frame) - gap - CGRectGetWidth(scoreL.bounds)/2,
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
            wordL.center = CGPointMake(CGRectGetMaxX(title.frame) + gap + CGRectGetWidth(wordL.bounds)/2,
                                       CGRectGetMidY(title.frame));
            [host addSubview:wordL];
            objc_setAssociatedObject(panel, &kWordLabelKey, wordL, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        // 5) 人点评 + 状态字：能读就直接加，读不到启动统一轮询（读到为止、弹窗消失即停）
        BOOL commentDone = TAMAddCommentLabel(panel);
        BOOL statusDone  = TAMAddStatusLabel(panel);
        if (!commentDone || !statusDone) TAMWatchStats(panel);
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
        NSNumber *frozen = objc_getAssociatedObject(panel, &kTargetHKey);
        CGFloat H;
        if (frozen) {
            H = frozen.doubleValue;
            if (CGRectGetHeight(panel.bounds) <= H + 1) return;
        } else {
            CGFloat contentH = tv.contentSize.height;
            if (contentH <= 0) return;
            H = MIN(top + contentH + kInset, supH - 40);
            if (H <= CGRectGetHeight(panel.bounds) + 1) return;
            objc_setAssociatedObject(panel, &kTargetHKey, @(H), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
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
    TAMExpand((UIView *)self);
}

static void TAMLayout(id self, SEL _cmd) {
    if (!TAMIsAbstractPanel((UIView *)self)) {
        if (gOrigLayout) gOrigLayout(self, _cmd);
        return;
    }
    if (gOrigLayout) gOrigLayout(self, _cmd);
    TAMAddStats((UIView *)self);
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
#pragma clang diagnostic pop
    });
}
