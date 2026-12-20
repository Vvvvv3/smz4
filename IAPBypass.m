#import <Foundation/Foundation.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdarg.h>

static NSHashTable *gObservers;
static NSMutableSet *gProducts;
static NSMutableArray *gFakeTransactions;
static BOOL gSwizzled = NO;

static char kFakeTxKey;
static char kFakePaymentKey;
static char kFakeIDKey;
static char kFakeDateKey;
static char kFakeStateKey;
static char kFakeReceiptKey;
static char kProductIDsKey;
static char kFakeProductInfoKey;
static char kResponseProductsKey;
static char kResponseInvalidKey;

static void bp_log(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[IAPBypass] %@", msg);
}

static SKPaymentTransaction *makeFakeTransaction(SKPayment *payment, BOOL restored) {
    SKPaymentTransaction *tx = [[SKPaymentTransaction alloc] init];
    if (!tx) return nil;
    if (payment) {
        objc_setAssociatedObject(tx, &kFakePaymentKey, payment, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(tx, &kFakeIDKey, [[NSUUID UUID] UUIDString], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tx, &kFakeDateKey, [NSDate date], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tx, &kFakeStateKey,
                             @(restored ? SKPaymentTransactionStateRestored : SKPaymentTransactionStatePurchased),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tx, &kFakeTxKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return tx;
}

static SKProduct *makeFakeProduct(NSString *pid) {
    SKProduct *p = [[SKProduct alloc] init];
    if (!p) return nil;
    NSDictionary *info = @{
        @"productIdentifier": pid ?: @"",
        @"localizedTitle": pid ?: @"",
        @"localizedDescription": @"Unlocked",
        @"price": [NSDecimalNumber zero],
        @"priceLocale": [NSLocale localeWithLocaleIdentifier:@"en_US"],
    };
    objc_setAssociatedObject(p, &kFakeProductInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return p;
}

static NSArray *currentObservers(SKPaymentQueue *queue) {
    NSMutableArray *arr = [NSMutableArray array];
    @synchronized (gObservers) {
        for (id o in gObservers.allObjects) {
            if (o && ![arr containsObject:o]) [arr addObject:o];
        }
    }
    Class cls = [SKPaymentQueue class];
    while (cls && cls != [NSObject class]) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *name = ivar_getName(ivars[i]);
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!name || !type || type[0] != '@') continue;
            if (!strstr(name, "observer")) continue;
            @try {
                id val = object_getIvar(queue, ivars[i]);
                if ([val isKindOfClass:[NSArray class]]) {
                    for (id o in (NSArray *)val)
                        if ([o isKindOfClass:[NSObject class]] && ![arr containsObject:o]) [arr addObject:o];
                } else if ([val isKindOfClass:[NSSet class]]) {
                    for (id o in (NSSet *)val)
                        if (![arr containsObject:o]) [arr addObject:o];
                }
            } @catch (NSException *e) {}
        }
        free(ivars);
        cls = class_getSuperclass(cls);
    }
    return arr;
}

static void deliverTransactions(SKPaymentQueue *queue, NSArray<SKPaymentTransaction *> *txs, BOOL restored) {
    NSArray *obs = currentObservers(queue);
    dispatch_async(dispatch_get_main_queue(), ^{
        for (id o in obs) {
            @try {
                if ([o respondsToSelector:@selector(paymentQueue:updatedTransactions:)]) {
                    [o paymentQueue:queue updatedTransactions:txs];
                }
                if (restored && [o respondsToSelector:@selector(paymentQueueRestoreCompletedTransactionsFinished:)]) {
                    [o paymentQueueRestoreCompletedTransactionsFinished:queue];
                }
            } @catch (NSException *e) {
                bp_log(@"observer exception: %@", e);
            }
        }
    });
}

static void fakeRestore(SKPaymentQueue *queue) {
    NSArray *pids;
    @synchronized (gProducts) { pids = [gProducts allObjects]; }
    NSMutableArray *txs = [NSMutableArray array];
    for (NSString *pid in pids) {
        SKMutablePayment *p = [[SKMutablePayment alloc] init];
        @try { [p setValue:pid forKey:@"productIdentifier"]; } @catch (NSException *e) {}
        p.quantity = 1;
        [txs addObject:makeFakeTransaction(p, YES)];
    }
    deliverTransactions(queue, txs, YES);
}

// ===== SKPaymentQueue =====
@interface SKPaymentQueue (IAPBypass)
- (void)bp_addPayment:(SKPayment *)payment;
- (void)bp_addTransactionObserver:(id<SKPaymentTransactionObserver>)observer;
- (void)bp_removeTransactionObserver:(id<SKPaymentTransactionObserver>)observer;
- (void)bp_restoreCompletedTransactions;
- (void)bp_restoreCompletedTransactionsWithApplicationUsername:(NSString *)username;
- (void)bp_finishTransaction:(SKPaymentTransaction *)transaction;
- (NSArray<SKPaymentTransaction *> *)bp_transactions;
+ (BOOL)bp_canMakePayments;
@end

@implementation SKPaymentQueue (IAPBypass)

- (void)bp_addPayment:(SKPayment *)payment {
    bp_log(@"addPayment intercepted: %@", payment.productIdentifier);
    if (payment.productIdentifier.length) {
        @synchronized (gProducts) { [gProducts addObject:payment.productIdentifier]; }
    }
    SKPaymentTransaction *tx = makeFakeTransaction(payment, NO);
    if (tx) {
        @synchronized (gFakeTransactions) { [gFakeTransactions addObject:tx]; }
        deliverTransactions(self, @[tx], NO);
    }
}

- (void)bp_addTransactionObserver:(id<SKPaymentTransactionObserver>)observer {
    if (observer) @synchronized (gObservers) { [gObservers addObject:observer]; }
    [self bp_addTransactionObserver:observer];
}

- (void)bp_removeTransactionObserver:(id<SKPaymentTransactionObserver>)observer {
    if (observer) @synchronized (gObservers) { [gObservers removeObject:observer]; }
    [self bp_removeTransactionObserver:observer];
}

- (void)bp_restoreCompletedTransactions { fakeRestore(self); }
- (void)bp_restoreCompletedTransactionsWithApplicationUsername:(NSString *)username { fakeRestore(self); }

- (void)bp_finishTransaction:(SKPaymentTransaction *)transaction {
    @synchronized (gFakeTransactions) { [gFakeTransactions removeObject:transaction]; }
}

- (NSArray<SKPaymentTransaction *> *)bp_transactions {
    NSArray *real = [self bp_transactions];
    @synchronized (gFakeTransactions) {
        if (gFakeTransactions.count == 0) return real;
        NSMutableArray *all = [NSMutableArray arrayWithArray:real ?: @[]];
        for (SKPaymentTransaction *tx in gFakeTransactions)
            if (![all containsObject:tx]) [all addObject:tx];
        return all;
    }
}

+ (BOOL)bp_canMakePayments { return YES; }

@end

// ===== SKPaymentTransaction =====
@interface SKPaymentTransaction (IAPBypass)
- (SKPayment *)bp_payment;
- (SKPaymentTransactionState)bp_transactionState;
- (NSString *)bp_transactionIdentifier;
- (NSDate *)bp_transactionDate;
- (NSData *)bp_transactionReceipt;
- (NSError *)bp_error;
@end

@implementation SKPaymentTransaction (IAPBypass)
- (SKPayment *)bp_payment {
    SKPayment *p = objc_getAssociatedObject(self, &kFakePaymentKey);
    return p ?: [self bp_payment];
}
- (SKPaymentTransactionState)bp_transactionState {
    NSNumber *s = objc_getAssociatedObject(self, &kFakeStateKey);
    return s ? (SKPaymentTransactionState)[s integerValue] : [self bp_transactionState];
}
- (NSString *)bp_transactionIdentifier {
    NSString *s = objc_getAssociatedObject(self, &kFakeIDKey);
    return s ?: [self bp_transactionIdentifier];
}
- (NSDate *)bp_transactionDate {
    NSDate *d = objc_getAssociatedObject(self, &kFakeDateKey);
    return d ?: [self bp_transactionDate];
}
- (NSData *)bp_transactionReceipt {
    if (objc_getAssociatedObject(self, &kFakeTxKey)) {
        NSData *d = objc_getAssociatedObject(self, &kFakeReceiptKey);
        if (!d) {
            d = [NSData dataWithBytes:"\x30\x00" length:2];
            objc_setAssociatedObject(self, &kFakeReceiptKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return d;
    }
    return [self bp_transactionReceipt];
}
- (NSError *)bp_error {
    return objc_getAssociatedObject(self, &kFakeTxKey) ? nil : [self bp_error];
}
@end

// ===== SKProduct 伪造 =====
@interface SKProduct (IAPBypass)
- (NSDictionary *)bp_fakeInfo;
- (NSString *)bp_productIdentifier;
- (NSString *)bp_localizedTitle;
- (NSString *)bp_localizedDescription;
- (NSDecimalNumber *)bp_price;
- (NSLocale *)bp_priceLocale;
@end

@implementation SKProduct (IAPBypass)
- (NSDictionary *)bp_fakeInfo {
    return objc_getAssociatedObject(self, &kFakeProductInfoKey);
}
- (NSString *)bp_productIdentifier {
    NSString *v = self.bp_fakeInfo[@"productIdentifier"];
    return v ?: [self bp_productIdentifier];
}
- (NSString *)bp_localizedTitle {
    NSString *v = self.bp_fakeInfo[@"localizedTitle"];
    return v ?: [self bp_localizedTitle];
}
- (NSString *)bp_localizedDescription {
    NSString *v = self.bp_fakeInfo[@"localizedDescription"];
    return v ?: [self bp_localizedDescription];
}
- (NSDecimalNumber *)bp_price {
    NSDecimalNumber *v = self.bp_fakeInfo[@"price"];
    return v ?: [self bp_price];
}
- (NSLocale *)bp_priceLocale {
    NSLocale *v = self.bp_fakeInfo[@"priceLocale"];
    return v ?: [self bp_priceLocale];
}
@end

// ===== SKProductsResponse 伪造 =====
@interface SKProductsResponse (IAPBypass)
- (NSArray<SKProduct *> *)bp_products;
- (NSArray<NSString *> *)bp_invalidProductIdentifiers;
@end

@implementation SKProductsResponse (IAPBypass)
- (NSArray<SKProduct *> *)bp_products {
    NSArray *v = objc_getAssociatedObject(self, &kResponseProductsKey);
    return v ?: [self bp_products];
}
- (NSArray<NSString *> *)bp_invalidProductIdentifiers {
    NSArray *v = objc_getAssociatedObject(self, &kResponseInvalidKey);
    return v ?: [self bp_invalidProductIdentifiers];
}
@end

// ===== SKProductsRequest 拦截 =====
@interface SKProductsRequest (IAPBypass)
- (instancetype)initWithBpProductIdentifiers:(NSSet<NSString *> *)productIdentifiers;
- (void)bp_start;
@end

@implementation SKProductsRequest (IAPBypass)

- (instancetype)initWithBpProductIdentifiers:(NSSet<NSString *> *)productIdentifiers {
    self = [self initWithBpProductIdentifiers:productIdentifiers];
    if (self) {
        objc_setAssociatedObject(self, &kProductIDsKey, productIdentifiers, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return self;
}

- (void)bp_start {
    NSSet *ids = objc_getAssociatedObject(self, &kProductIDsKey);
    if (ids.count == 0) {
        @try { ids = [self valueForKey:@"productIdentifiers"]; } @catch (NSException *e) {}
    }
    if (ids.count == 0) {
        [self bp_start];
        return;
    }

    NSMutableArray *products = [NSMutableArray array];
    for (NSString *pid in ids) [products addObject:makeFakeProduct(pid)];

    SKProductsResponse *resp = [[SKProductsResponse alloc] init];
    objc_setAssociatedObject(resp, &kResponseProductsKey, products, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(resp, &kResponseInvalidKey, @[], OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    id delegate = self.delegate;
    bp_log(@"SKProductsRequest intercepted: %@ -> %lu products", ids, (unsigned long)products.count);

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([delegate respondsToSelector:@selector(productsRequest:didReceiveResponse:)]) {
            [delegate productsRequest:self didReceiveResponse:resp];
        }
        if ([delegate respondsToSelector:@selector(requestDidFinish:)]) {
            [delegate requestDidFinish:self];
        }
    });
}

@end

// ===== 网络日志（诊断） =====
@interface NSURLSession (IAPNetLog)
- (NSURLSessionDataTask *)bp_dataTaskWithRequest:(NSURLRequest *)request
                               completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler;
- (NSURLSessionDataTask *)bp_dataTaskWithRequest:(NSURLRequest *)request;
@end

@implementation NSURLSession (IAPNetLog)
- (NSURLSessionDataTask *)bp_dataTaskWithRequest:(NSURLRequest *)request
                               completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    bp_log(@"[NET] %@ %@", request.HTTPMethod, request.URL.absoluteString);
    return [self bp_dataTaskWithRequest:request completionHandler:completionHandler];
}
- (NSURLSessionDataTask *)bp_dataTaskWithRequest:(NSURLRequest *)request {
    bp_log(@"[NET] %@ %@", request.HTTPMethod, request.URL.absoluteString);
    return [self bp_dataTaskWithRequest:request];
}
@end

static void exchangeInstance(Class cls, SEL orig, SEL swiz) {
    Method m1 = class_getInstanceMethod(cls, orig);
    Method m2 = class_getInstanceMethod(cls, swiz);
    if (!m1 || !m2) {
        bp_log(@"missing instance method %@ on %@", NSStringFromSelector(orig), cls);
        return;
    }
    method_exchangeImplementations(m1, m2);
}

static void exchangeClass(Class cls, SEL orig, SEL swiz) {
    Method m1 = class_getClassMethod(cls, orig);
    Method m2 = class_getClassMethod(cls, swiz);
    if (!m1 || !m2) return;
    method_exchangeImplementations(m1, m2);
}

static void setupSwizzles(void) {
    Class queueCls = NSClassFromString(@"SKPaymentQueue");
    Class txCls = NSClassFromString(@"SKPaymentTransaction");
    Class prodCls = NSClassFromString(@"SKProduct");
    Class respCls = NSClassFromString(@"SKProductsResponse");
    Class reqCls = NSClassFromString(@"SKProductsRequest");
    if (!queueCls || !txCls) return;

    exchangeInstance(queueCls, @selector(addPayment:), @selector(bp_addPayment:));
    exchangeInstance(queueCls, @selector(addTransactionObserver:), @selector(bp_addTransactionObserver:));
    exchangeInstance(queueCls, @selector(removeTransactionObserver:), @selector(bp_removeTransactionObserver:));
    exchangeInstance(queueCls, @selector(restoreCompletedTransactions), @selector(bp_restoreCompletedTransactions));

    SEL restoreUserSel = NSSelectorFromString(@"restoreCompletedTransactionsWithApplicationUsername:");
    if (class_getInstanceMethod(queueCls, restoreUserSel)) {
        exchangeInstance(queueCls, restoreUserSel,
                         @selector(bp_restoreCompletedTransactionsWithApplicationUsername:));
    }

    exchangeInstance(queueCls, @selector(finishTransaction:), @selector(bp_finishTransaction:));
    exchangeInstance(queueCls, @selector(transactions), @selector(bp_transactions));
    exchangeClass(queueCls, @selector(canMakePayments), @selector(bp_canMakePayments));

    exchangeInstance(txCls, @selector(payment), @selector(bp_payment));
    exchangeInstance(txCls, @selector(transactionState), @selector(bp_transactionState));
    exchangeInstance(txCls, @selector(transactionIdentifier), @selector(bp_transactionIdentifier));
    exchangeInstance(txCls, @selector(transactionDate), @selector(bp_transactionDate));
    exchangeInstance(txCls, @selector(error), @selector(bp_error));

    SEL receiptSel = NSSelectorFromString(@"transactionReceipt");
    if (class_getInstanceMethod(txCls, receiptSel)) {
        exchangeInstance(txCls, receiptSel, @selector(bp_transactionReceipt));
    }

    if (prodCls) {
        exchangeInstance(prodCls, @selector(productIdentifier), @selector(bp_productIdentifier));
        exchangeInstance(prodCls, @selector(localizedTitle), @selector(bp_localizedTitle));
        exchangeInstance(prodCls, @selector(localizedDescription), @selector(bp_localizedDescription));
        exchangeInstance(prodCls, @selector(price), @selector(bp_price));
        exchangeInstance(prodCls, @selector(priceLocale), @selector(bp_priceLocale));
    }
    if (respCls) {
        exchangeInstance(respCls, @selector(products), @selector(bp_products));
        exchangeInstance(respCls, @selector(invalidProductIdentifiers), @selector(bp_invalidProductIdentifiers));
    }
    if (reqCls) {
        exchangeInstance(reqCls, @selector(initWithProductIdentifiers:),
                         @selector(initWithBpProductIdentifiers:));
        exchangeInstance(reqCls, @selector(start), @selector(bp_start));
    }

    Class sessionCls = [NSURLSession class];
    exchangeInstance(sessionCls, @selector(dataTaskWithRequest:completionHandler:),
                     @selector(bp_dataTaskWithRequest:completionHandler:));
    exchangeInstance(sessionCls, @selector(dataTaskWithRequest:),
                     @selector(bp_dataTaskWithRequest:));

    bp_log(@"swizzles installed");
}

static void trySetup(void) {
    if (gSwizzled) return;
    if (!NSClassFromString(@"SKPaymentQueue")) return;
    gSwizzled = YES;
    setupSwizzles();
}

__attribute__((constructor))
static void initIAPBypass(void) {
    gObservers = [NSHashTable weakObjectsHashTable];
    gProducts = [NSMutableSet set];
    gFakeTransactions = [NSMutableArray array];
    bp_log(@"dylib loaded v2");
    trySetup();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ trySetup(); });
}
