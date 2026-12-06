#import "KeyboardTestDocumentProxy.h"

@implementation KeyboardTestDocumentProxy {
    NSMutableArray<NSString *> *_insertedTexts;
    NSUInteger _deleteCount;
    NSMutableString *_document;
}

- (instancetype)init {
    if ((self = [super init])) {
        _insertedTexts = [NSMutableArray array];
        _document = [NSMutableString string];
    }
    return self;
}

- (NSUUID *)documentIdentifier { return self.testDocumentIdentifier; }
- (NSArray<NSString *> *)insertedTexts { return [_insertedTexts copy]; }
- (NSUInteger)deleteCount { return _deleteCount; }
- (NSString *)documentText { return [_document copy]; }
- (void)setDocumentText:(NSString *)text { [_document setString:text]; }
- (NSString *)documentContextBeforeInput { return [_document copy]; }
- (NSString *)documentContextAfterInput { return @""; }
- (NSString *)selectedText { return nil; }
- (UITextInputMode *)documentInputMode { return nil; }
- (BOOL)hasText { return _insertedTexts.count > 0; }
- (void)insertText:(NSString *)text {
    [_insertedTexts addObject:text];
    [_document appendString:text];
}
- (void)deleteBackward {
    _deleteCount += 1;
    if (_document.length == 0) { return; }
    NSRange last = [_document rangeOfComposedCharacterSequenceAtIndex:_document.length - 1];
    [_document deleteCharactersInRange:last];
}
- (void)adjustTextPositionByCharacterOffset:(NSInteger)offset {}
- (void)setMarkedText:(NSString *)markedText selectedRange:(NSRange)selectedRange {}
- (void)unmarkText {}
- (UIKeyboardAppearance)keyboardAppearance { return self.testKeyboardAppearance; }
- (UIReturnKeyType)returnKeyType { return UIReturnKeyDefault; }

@end
