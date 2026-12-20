#import <Foundation/Foundation.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSHashTable *gObservers;
static NSMutableSet *gProducts;
static NSMutableArray *gFakeTransactions;
static BOOL gSwizzled = NO;

static char kFakeTxKey;
static char kRestoredTxKey;
static char kFakePaymentKey;
static char kFakeIDKey;
static char kFakeDateKey;
static char kFakeStateKey;
static char kFakeReceiptKey;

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
    objc_setAssociatedObject(tx, &kFakeIDKey,
                             [[NSUUID UUID] UUIDString],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tx, &kFakeDateKey,
                             [NSDate date],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tx, &kFakeStateKey,
                             @(restored ? SKPaymentTransactionStateRestored
                                        : SKPaymentTransactionStatePurchased),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tx, &kFakeTxKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (restored) {
        objc_setAssociatedObject(tx, &kRestoredTxKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return tx;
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
                    for (id o in (NSArray *)val) {
                        if ([o isKindOfClass:[NSObject class]] && ![arr containsObject:o]) {
                            [arr addObject:o];
                        }
                    }
                } else if ([val isKindOfClass:[NSSet class]]) {
                    for (id o in (NSSet *)val) {
                        if (![arr containsObject:o]) [arr addObject:o];
                    }
                }
            } @catch (NSException *e) {
            }
        }
        free(ivars);
        cls = class_getSuperclass(cls);
    }

    return arr;
}

static void deliverTransactions(SKPaymentQueue *queue,
                                NSArray<SKPaymentTransaction *> *txs,
                                BOOL restored) {
    NSArray *obs = currentObservers(queue);

    dispatch_async(dispatch_get_main_queue(), ^{
        for (id o in obs) {
            @try {
                if ([o respondsToSelector:@selector(paymentQueue:updatedTransactions:)]) {
                    [o paymentQueue:queue updatedTransactions:txs];
                }
                if (restored &&
                    [o respondsToSelector:@selector(paymentQueueRestoreCompletedTransactionsFinished:)]) {
                    [o paymentQueueRestoreCompletedTransactionsFinished:queue];
                }
            } @catch (NSException *e) {
                bp_log(@"observer callback exception: %@", e);
            }
        }
    });
}

static void fakeRestore(SKPaymentQueue *queue) {
    NSArray *pids = nil;
    @synchronized (gProducts) {
        pids = [gProducts allObjects];
    }

    NSMutableArray *txs = [NSMutableArray array];
    for (NSString *pid in pids) {
        SKMutablePayment *p = [[SKMutablePayment alloc] init];
        @try {
            [p setValue:pid forKey:@"productIdentifier"];
        } @catch (NSException *e) {
            bp_log(@"set productIdentifier failed: %@", e);
        }
        p.quantity = 1;

        SKPaymentTransaction *tx = makeFakeTransaction(p, YES);
        if (tx) [txs addObject:tx];
    }

    bp_log(@"restore intercepted, products=%lu", (unsigned long)txs.count);
    deliverTransactions(queue, txs, YES);
}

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
    NSString *pid = payment.productIdentifier;
    bp_log(@"addPayment intercepted: %@", pid);

    if (pid.length) {
        @synchronized (gProducts) {
            [gProducts addObject:pid];
        }
    }

    SKPaymentTransaction *tx = makeFakeTransaction(payment, NO);
    if (tx) {
        @synchronized (gFakeTransactions) {
            [gFakeTransactions addObject:tx];
        }
        deliverTransactions(self, @[tx], NO);
    }
}

- (void)bp_addTransactionObserver:(id<SKPaymentTransactionObserver>)observer {
    bp_log(@"addTransactionObserver: %@", observer);
    if (observer) {
        @synchronized (gObservers) {
            [gObservers addObject:observer];
        }
    }
    [self bp_addTransactionObserver:observer];
}

- (void)bp_removeTransactionObserver:(id<SKPaymentTransactionObserver>)observer {
    if (observer) {
        @synchronized (gObservers) {
            [gObservers removeObject:observer];
        }
    }
    [self bp_removeTransactionObserver:observer];
}

- (void)bp_restoreCompletedTransactions {
    fakeRestore(self);
}

- (void)bp_restoreCompletedTransactionsWithApplicationUsername:(NSString *)username {
    fakeRestore(self);
}

- (void)bp_finishTransaction:(SKPaymentTransaction *)transaction {
    bp_log(@"finishTransaction: %@", transaction.transactionIdentifier);
    if (transaction) {
        @synchronized (gFakeTransactions) {
            [gFakeTransactions removeObject:transaction];
        }
    }
}

- (NSArray<SKPaymentTransaction *> *)bp_transactions {
    NSArray *real = [self bp_transactions];
    @synchronized (gFakeTransactions) {
        if (gFakeTransactions.count == 0) return real;
        NSMutableArray *all = [NSMutableArray arrayWithArray:real ?: @[]];
        for (SKPaymentTransaction *tx in gFakeTransactions) {
            if (![all containsObject:tx]) [all addObject:tx];
        }
        return all;
    }
}

+ (BOOL)bp_canMakePayments {
    return YES;
}

@end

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
    if (p) return p;
    return [self bp_payment];
}

- (SKPaymentTransactionState)bp_transactionState {
    NSNumber *state = objc_getAssociatedObject(self, &kFakeStateKey);
    if (state) return (SKPaymentTransactionState)[state integerValue];
    return [self bp_transactionState];
}

- (NSString *)bp_transactionIdentifier {
    NSString *v = objc_getAssociatedObject(self, &kFakeIDKey);
    if (v) return v;
    return [self bp_transactionIdentifier];
}

- (NSDate *)bp_transactionDate {
    NSDate *v = objc_getAssociatedObject(self, &kFakeDateKey);
    if (v) return v;
    return [self bp_transactionDate];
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
    if (objc_getAssociatedObject(self, &kFakeTxKey)) return nil;
    return [self bp_error];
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
    if (!m1 || !m2) {
        bp_log(@"missing class method %@ on %@", NSStringFromSelector(orig), cls);
        return;
    }
    method_exchangeImplementations(m1, m2);
}

static void setupSwizzles(void) {
    Class queueCls = NSClassFromString(@"SKPaymentQueue");
    Class txCls = NSClassFromString(@"SKPaymentTransaction");
    if (!queueCls || !txCls) {
        bp_log(@"StoreKit classes not found");
        return;
    }

    exchangeInstance(queueCls, @selector(addPayment:), @selector(bp_addPayment:));
    exchangeInstance(queueCls, @selector(addTransactionObserver:), @selector(bp_addTransactionObserver:));
    exchangeInstance(queueCls, @selector(removeTransactionObserver:), @selector(bp_removeTransactionObserver:));
    exchangeInstance(queueCls, @selector(restoreCompletedTransactions), @selector(bp_restoreCompletedTransactions));
    if (class_getInstanceMethod(queueCls, @selector(restoreCompletedTransactionsWithApplicationUsername:))) {
        exchangeInstance(queueCls,
                         @selector(restoreCompletedTransactionsWithApplicationUsername:),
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
    if (class_getInstanceMethod(txCls, @selector(transactionReceipt))) {
        exchangeInstance(txCls, @selector(transactionReceipt), @selector(bp_transactionReceipt));
    }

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

    bp_log(@"dylib loaded");
    trySetup();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        trySetup();
    });
}
