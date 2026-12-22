// Runs a block and returns the Objective-C exception it raised, if any: Swift cannot catch those,
// and UIKit raises one when a keyboard reads its text proxy too early in some apps.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
NSException *_Nullable OperatorTry(NS_NOESCAPE void (^block)(void));
// A disconnected proxy can return nil despite UIKit declaring a nonnull UUID.
// Keep that value in Objective-C so Swift does not trap while bridging it.
NSString *_Nullable OperatorDocumentIdentifier(id<UITextDocumentProxy> proxy);
NS_ASSUME_NONNULL_END
