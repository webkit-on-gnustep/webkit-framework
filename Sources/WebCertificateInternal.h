#import "WebCertificate.h"

@interface WebCertificate (Internal)
/* Takes a reference to certificate (a GTlsCertificate); nil for NULL. */
+ (WebCertificate *)_certificateWithTLSCertificate:(void *)certificate;
- (void *)_tlsCertificate;
@end
