#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface KeyboardTestDocumentProxy : NSObject <UITextDocumentProxy>
@property (nullable, nonatomic, copy) NSUUID *testDocumentIdentifier;
@property (nonatomic) UIKeyboardAppearance testKeyboardAppearance;
@property (nonatomic, readonly) NSArray<NSString *> *insertedTexts;
@property (nonatomic, readonly) NSUInteger deleteCount;
@property (nonatomic, copy) NSString *documentText;
@end

NS_ASSUME_NONNULL_END
