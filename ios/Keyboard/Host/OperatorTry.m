#import "OperatorTry.h"

NSException *_Nullable OperatorTry(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
    } @catch (NSException *exception) {
        return exception;
    }
    return nil;
}

NSString *_Nullable OperatorDocumentIdentifier(id<UITextDocumentProxy> proxy) {
    return proxy.documentIdentifier.UUIDString;
}
