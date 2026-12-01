#import <CommonCrypto/CommonDigest.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <dlfcn.h>

// High-risk action keywords: never abort whole-screen observation because a page
// contains one of these buttons; instead mark the specific target for explicit
// one-shot user confirmation before executing.
static BOOL MSPhoneConfirmRequired(NSString *s) {
    if (![s isKindOfClass:NSString.class] || !s.length) return NO;
    for (NSString *term in [@"发送|傳送|發送|发消息|支付|付款|立即支付|确认支付|转账|轉帳|购买|購買|立即购买|下单|结账|结算|订阅|訂閱|删除|清空|注销|卸载|提交订单|确认提交|确认|確定|确定|同意|允许|確認|confirm|agree|allow|授权登录|允许访问|send|pay|payment|checkout|purchase|buy|transfer|delete|remove|unsubscribe|submit order|confirm order|authorize" componentsSeparatedByString:@"|"])
        if ([s rangeOfString:term options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

// Secret / credential fields are never read, never sent to the model, and never
// typed into automatically.
static BOOL MSPhoneSecretField(NSString *tag, NSDictionary *attrs) {
    if ([tag isEqualToString:@"XCUIElementTypeSecureTextField"]) return YES;
    NSString *joined = [NSString stringWithFormat:@"%@ %@ %@",
        attrs[@"label"] ?: @"", attrs[@"name"] ?: @"", attrs[@"placeholderValue"] ?: @""];
    for (NSString *term in [@"密码|密碼|口令|验证码|驗證碼|动态码|支付密码|银行卡|卡号|安全码|身份证|password|passcode|pin code|otp|verification code|cvv|card number|security code" componentsSeparatedByString:@"|"])
        if ([joined rangeOfString:term options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

// Natural-language goal gate for request_phone_session: rejects pure questions,
// hypotheticals, or negations while allowing genuine cross-app tasks (including
// tasks whose final step like sending a message will require per-action confirmation).
static BOOL MSPhoneGroundedGoal(NSString *turn, id goal) {
    if (![turn isKindOfClass:NSString.class] || ![goal isKindOfClass:NSString.class]) return NO;
    NSString *t = [turn stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *g = [goal stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (t.length < 2 || g.length < 2 || g.length > 256) return NO;
    for (NSString *veto in [@"不要帮|不用帮|别帮|别点|别操作|假设|假如|如果我|举例说明|怎么操作|如何操作|教我怎么|是什么意思|为什么会|don't touch|do not click|how do i|what if" componentsSeparatedByString:@"|"])
        if ([t rangeOfString:veto options:NSCaseInsensitiveSearch].location != NSNotFound) return NO;
    // Reject obvious purely secret/credential extraction requests.
    for (NSString *secret in [@"密码|密碼|验证码|驗證碼|银行卡|卡号|cvv|password|passcode" componentsSeparatedByString:@"|"])
        if ([t rangeOfString:secret options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [g rangeOfString:secret options:NSCaseInsensitiveSearch].location != NSNotFound) return NO;
    return YES;
}

static NSData *MSPhoneDigest(NSString *xml) {
    NSData *bytes = [xml dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, hash);
    return [NSData dataWithBytes:hash length:sizeof(hash)];
}

static NSString *MSPhoneCleanText(id raw, NSUInteger maxLen) {
    if (![raw isKindOfClass:NSString.class]) return @"";
    NSString *s = [(NSString *)raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:MIN(s.length, maxLen)];
    for (NSUInteger i = 0; i < s.length && out.length < maxLen; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < 0x20 || c == 0x7f) [out appendString:@" "];
        else [out appendFormat:@"%C", c];
    }
    return [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

static BOOL MSPhoneSafeXPathLiteral(NSString *s) {
    return s.length > 0 && s.length <= 64 && ![s containsString:@"'"] && ![s containsString:@"\""] &&
        ![s containsString:@"\\"] && [s rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}

// Universal cross-app WDA XML screen observer. Works on any foreground iOS app
// without per-app hardcoded recipes. Excludes hidden elements and password fields.
@interface MSPhonePreview : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) NSMutableArray<NSString *> *lines;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *targets;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *xpathCounts;
@property (nonatomic) NSInteger depth, apps, hiddenDepth, secretDepth;
@property (nonatomic) NSUInteger nextID;
@property (nonatomic) CGSize screenSize;
@property (nonatomic) BOOL secretDetected;
@property (nonatomic, copy) NSString *bundle;
@property (nonatomic, copy) NSString *appName;
@end

@implementation MSPhonePreview

- (void)parser:(NSXMLParser *)p didStartElement:(NSString *)tag
  namespaceURI:(NSString *)uri qualifiedName:(NSString *)q attributes:(NSDictionary *)a {
    (void)uri; (void)q;
    if (++_depth > 160) { [p abortParsing]; return; }
    if (_hiddenDepth > 0 || _secretDepth > 0) return;

    if ([tag isEqualToString:@"XCUIElementTypeApplication"]) {
        ++_apps;
        _appName = MSPhoneCleanText(a[@"name"] ?: a[@"label"], 48);
        double w = [a[@"width"] doubleValue], h = [a[@"height"] doubleValue];
        if (isfinite(w) && isfinite(h) && w >= 100. && h >= 100.) _screenSize = CGSizeMake(w, h);
        return;
    }

    if ([a[@"visible"] isEqualToString:@"false"]) { _hiddenDepth = _depth; return; }
    if (MSPhoneSecretField(tag, a)) { _secretDetected = YES; _secretDepth = _depth; return; }
    if (_lines.count >= 64) return;

    double x = [a[@"x"] doubleValue], y = [a[@"y"] doubleValue];
    double w = [a[@"width"] doubleValue], h = [a[@"height"] doubleValue];
    BOOL hasRect = isfinite(x) && isfinite(y) && isfinite(w) && isfinite(h) && w > 1. && h > 1.;
    double cx = hasRect ? x + w * 0.5 : 0., cy = hasRect ? y + h * 0.5 : 0.;
    if (hasRect && _screenSize.width > 0 && _screenSize.height > 0) {
        if (cx < -2. || cy < -2. || cx > _screenSize.width + 2. || cy > _screenSize.height + 2.) return;
    }

    BOOL enabled = ![a[@"enabled"] isEqualToString:@"false"];
    BOOL isInput = [@[@"XCUIElementTypeTextField", @"XCUIElementTypeSearchField", @"XCUIElementTypeTextView"] containsObject:tag];
    BOOL isScroll = [@[@"XCUIElementTypeScrollView", @"XCUIElementTypeCollectionView", @"XCUIElementTypeTable"] containsObject:tag];
    BOOL isClickable = [@[@"XCUIElementTypeButton", @"XCUIElementTypeCell", @"XCUIElementTypeLink",
        @"XCUIElementTypeTabBarItem", @"XCUIElementTypeSwitch", @"XCUIElementTypeMenuItem",
        @"XCUIElementTypeSegmentedControl"] containsObject:tag];
    BOOL isText = [tag isEqualToString:@"XCUIElementTypeStaticText"];
    BOOL isLabeledOther = ([tag isEqualToString:@"XCUIElementTypeOther"] || [tag isEqualToString:@"XCUIElementTypeImage"]) && enabled;

    NSString *label = MSPhoneCleanText(a[@"label"], 64);
    NSString *name = MSPhoneCleanText(a[@"name"], 64);
    NSString *placeholder = MSPhoneCleanText(a[@"placeholderValue"], 48);
    NSString *display = label.length ? label : (name.length ? name : placeholder);
    if (isScroll && !display.length) display = [tag substringFromIndex:@"XCUIElementType".length];

    if (isInput && !display.length) display = @"输入框";
    if (!display.length) return;
    if (isLabeledOther && !label.length && !name.length) return;

    // Never leak existing text inside potentially sensitive fields.
    NSString *roleName = isInput ? @"输入框" : isScroll ? @"滚动区" : isClickable ? @"可点" : isText ? @"文本" : @"元素";
    BOOL interactive = enabled && hasRect && (isInput || isScroll || isClickable || isLabeledOther || (isText && w >= 12. && h >= 12.));
    BOOL confirm = MSPhoneConfirmRequired(display);

    if (interactive) {
        NSString *eid = [NSString stringWithFormat:@"e%lu", (unsigned long)(++_nextID)];
        NSString *xpath = @"";
        if (label.length && MSPhoneSafeXPathLiteral(label)) {
            xpath = [NSString stringWithFormat:@"//%@[@visible='true' and @enabled='true' and @label='%@']", tag, label];
        } else if (name.length && MSPhoneSafeXPathLiteral(name)) {
            xpath = [NSString stringWithFormat:@"//%@[@visible='true' and @enabled='true' and @name='%@']", tag, name];
        }
        if (xpath.length) {
            NSUInteger c = [_xpathCounts[xpath] unsignedIntegerValue] + 1;
            _xpathCounts[xpath] = @(c);
        }
        _targets[eid] = @{
            @"id": eid,
            @"tag": tag,
            @"role": roleName,
            @"label": display,
            @"x": @(round(cx)),
            @"y": @(round(cy)),
            @"w": @(round(w)),
            @"h": @(round(h)),
            @"input": @(isInput),
            @"scroll": @(isScroll),
            @"confirm": @(confirm),
            @"xpath": xpath,
            @"source": @"xml"
        };
        [_lines addObject:[NSString stringWithFormat:@"[%@] %@%@(%d,%d): %@",
            eid, roleName, confirm ? @"[需确认]" : @"", (int)round(cx), (int)round(cy), display]];
    } else if (isText) {
        [_lines addObject:[NSString stringWithFormat:@"文本: %@", display]];
    }
}

- (void)parser:(NSXMLParser *)p didEndElement:(NSString *)tag
  namespaceURI:(NSString *)uri qualifiedName:(NSString *)q {
    (void)p; (void)tag; (void)uri; (void)q;
    if (_depth == _hiddenDepth) _hiddenDepth = 0;
    if (_depth == _secretDepth) _secretDepth = 0;
    if (_depth > 0) --_depth;
}

- (void)finalizeUniqueness {
    for (NSString *eid in [_targets.allKeys copy]) {
        NSDictionary *item = _targets[eid];
        NSString *xpath = item[@"xpath"];
        if (xpath.length && [_xpathCounts[xpath] unsignedIntegerValue] != 1) {
            NSMutableDictionary *copy = [item mutableCopy];
            copy[@"xpath"] = @"";
            _targets[eid] = copy;
        }
    }
}

@end

// Optional on-device Vision OCR fallback when an app uses custom rendering
// (video feeds, games, canvas, unlabeled WebViews). Dynamically loaded so
// neither App nor Plugin gains a hard link dependency. Screenshots stay local.
static NSUInteger MSPhoneOCRMerge(NSData *pngData, CGSize screenPts,
                                  NSMutableArray<NSString *> *lines,
                                  NSMutableDictionary<NSString *, NSDictionary *> *targets,
                                  NSUInteger *nextID) {
    if (!pngData.length || screenPts.width < 100. || screenPts.height < 100. || !lines || !targets || !nextID) return 0;
    static BOOL visionLoaded = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        visionLoaded = dlopen("/System/Library/Frameworks/Vision.framework/Vision", RTLD_LAZY | RTLD_LOCAL) != NULL;
    });
    if (!visionLoaded) return 0;
    Class reqCls = NSClassFromString(@"VNRecognizeTextRequest");
    Class handlerCls = NSClassFromString(@"VNImageRequestHandler");
    if (!reqCls || !handlerCls) return 0;

    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)pngData, NULL);
    if (!src) return 0;
    CGImageRef cgImg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!cgImg) return 0;

    NSUInteger added = 0;
    @try {
        id req = [[reqCls alloc] init];
        if ([req respondsToSelector:NSSelectorFromString(@"setRecognitionLevel:")]) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(req, NSSelectorFromString(@"setRecognitionLevel:"), 0);
        }
        if ([req respondsToSelector:NSSelectorFromString(@"setUsesLanguageCorrection:")]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(req, NSSelectorFromString(@"setUsesLanguageCorrection:"), YES);
        }
        if ([req respondsToSelector:NSSelectorFromString(@"setRecognitionLanguages:")]) {
            ((void (*)(id, SEL, id))objc_msgSend)(req, NSSelectorFromString(@"setRecognitionLanguages:"), @[@"zh-Hans", @"en-US"]);
        }
        SEL initSel = NSSelectorFromString(@"initWithCGImage:options:");
        id handler = ((id (*)(id, SEL, CGImageRef, id))objc_msgSend)([handlerCls alloc], initSel, cgImg, @{});
        SEL perfSel = NSSelectorFromString(@"performRequests:error:");
        NSError *err = nil;
        BOOL ok = handler && ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(handler, perfSel, @[req], &err);
        if (ok) {
            NSArray *results = [req valueForKey:@"results"];
            for (id obs in results) {
                if (lines.count >= 80 || added >= 24) break;
                SEL topSel = NSSelectorFromString(@"topCandidates:");
                if (![obs respondsToSelector:topSel]) continue;
                NSArray *cands = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(obs, topSel, 1);
                id top = cands.firstObject;
                NSString *text = MSPhoneCleanText([top valueForKey:@"string"], 64);
                if (!text.length) continue;
                if (MSPhoneSecretField(@"", @{@"label": text})) continue;
                NSValue *boxVal = [obs valueForKey:@"boundingBox"];
                CGRect box = CGRectZero;
                if ([boxVal isKindOfClass:NSValue.class] && strcmp([boxVal objCType], @encode(CGRect)) == 0)
                    [boxVal getValue:&box];
                if (CGRectIsEmpty(box)) continue;
                double cx = round((box.origin.x + box.size.width * 0.5) * screenPts.width);
                double cy = round((1.0 - (box.origin.y + box.size.height * 0.5)) * screenPts.height);
                BOOL confirm = MSPhoneConfirmRequired(text);
                NSString *oid = [NSString stringWithFormat:@"o%lu", (unsigned long)(++(*nextID))];
                targets[oid] = @{
                    @"id": oid,
                    @"tag": @"OCRText",
                    @"role": @"OCR文字",
                    @"label": text,
                    @"x": @(cx),
                    @"y": @(cy),
                    @"w": @(round(box.size.width * screenPts.width)),
                    @"h": @(round(box.size.height * screenPts.height)),
                    @"input": @NO,
                    @"scroll": @NO,
                    @"confirm": @(confirm),
                    @"xpath": @"",
                    @"source": @"ocr"
                };
                [lines addObject:[NSString stringWithFormat:@"[%@] OCR%@(%d,%d): %@",
                    oid, confirm ? @"[需确认]" : @"", (int)cx, (int)cy, text]];
                ++added;
            }
        }
    } @catch (NSException *ex) { (void)ex; }
    CGImageRelease(cgImg);
    return added;
}

static NSArray *MSPhoneSchemas(void) {
    return @[
        @{@"type": @"function", @"function": @{
            @"name": @"phone_observe",
            @"description": @"观察当前手机前台应用和屏幕可见元素/文字（自动隐藏密码框）。打开应用或执行操作后必须再次调用以核对真实结果；画面元素稀疏时可设 use_ocr=true 启用本机 OCR。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{
                @"use_ocr": @{@"type": @"boolean", @"description": @"可选，是否补充本机 OCR 识别画面文字及坐标。"}
            }}
        }},
        @{@"type": @"function", @"function": @{
            @"name": @"phone_open_app",
            @"description": @"打开指定名称的手机应用。仅发起打开，不等于任务完成；调用后必须调用 phone_observe 核实界面并继续完成用户目标。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{
                @"app_name": @{@"type": @"string", @"description": @"应用名称（如 抖音、QQ、网易云音乐、设置、Safari 等）。"}
            }, @"required": @[@"app_name"]}
        }},
        @{@"type": @"function", @"function": @{
            @"name": @"phone_tap",
            @"description": @"点击最近一次 phone_observe 返回的元素或 OCR 编号（如 e3 或 o1）。若目标含发送、付款、删除等高风险动作，系统会自动弹窗向用户确认。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{
                @"target_id": @{@"type": @"string", @"description": @"最近一次观察结果中的元素编号（如 e1、o2）。"}
            }, @"required": @[@"target_id"]}
        }},
        @{@"type": @"function", @"function": @{
            @"name": @"phone_swipe",
            @"description": @"在屏幕或指定滚动区域执行滑动（刷视频用 up，向下翻列表用 up，回到顶部用 down，左右切换用 left/right）。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{
                @"direction": @{@"type": @"string", @"enum": @[@"up", @"down", @"left", @"right"]},
                @"target_id": @{@"type": @"string", @"description": @"可选，最近一次观察中的滚动区域编号；省略则全屏滑动。"}
            }, @"required": @[@"direction"]}
        }},
        @{@"type": @"function", @"function": @{
            @"name": @"phone_input",
            @"description": @"向最近一次观察中的非密码输入框填写文字。支持中英文、数字和常用标点；若需按回车/搜索可传 submit=true。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{
                @"target_id": @{@"type": @"string", @"description": @"最近一次观察中的输入框编号（如 e4）。"},
                @"text": @{@"type": @"string", @"description": @"要输入的文字内容。"},
                @"submit": @{@"type": @"boolean", @"description": @"可选，是否在输入后发送回车/搜索。"}
            }, @"required": @[@"target_id", @"text"]}
        }},
        @{@"type": @"function", @"function": @{
            @"name": @"phone_back",
            @"description": @"返回当前应用的上一页（边缘右滑返回）。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{}}
        }},
        @{@"type": @"function", @"function": @{
            @"name": @"phone_home",
            @"description": @"返回手机主屏幕桌面。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{}}
        }},
        @{@"type": @"function", @"function": @{
            @"name": @"phone_ask_user",
            @"description": @"当屏幕上出现多个候选目标（如同名联系人、多个版本）或需要用户决定下一步时，停下来简短明确地询问用户，不要瞎猜。",
            @"parameters": @{@"type": @"object", @"additionalProperties": @NO, @"properties": @{
                @"question": @{@"type": @"string", @"description": @"向用户提出的简短简体中文问题或选项。"}
            }, @"required": @[@"question"]}
        }}
    ];
}
