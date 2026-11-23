#import <Foundation/Foundation.h>

/// Runs `block` and turns an Objective-C exception (which Swift cannot catch, and which would otherwise abort the whole
/// app) into a normal error. Apple's audio engine raises these, e.g. "Failed to create tap due to format mismatch".
BOOL MDCatchException(NS_NOESCAPE void (^_Nonnull block)(void), NSError * _Nullable * _Nullable error);
