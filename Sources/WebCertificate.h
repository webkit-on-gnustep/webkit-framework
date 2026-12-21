/* WebCertificate - a certificate a site presented, and those that vouch
 * for it, for showing how a connection is secured.
 */
#import <Foundation/Foundation.h>

/* What is wrong with a certificate, as a bit mask (WebView's
 * -certificateErrors, and the frame load delegate when a load was stopped
 * for it). 0 when nothing is. */
enum {
    WebCertificateErrorUnknownCA    = 1 << 0,  /* not signed by a known authority */
    WebCertificateErrorBadIdentity  = 1 << 1,  /* not for this site's name */
    WebCertificateErrorNotActivated = 1 << 2,  /* not valid yet */
    WebCertificateErrorExpired      = 1 << 3,
    WebCertificateErrorRevoked      = 1 << 4,
    WebCertificateErrorInsecure     = 1 << 5,  /* weak algorithm */
    WebCertificateErrorGeneric      = 1 << 6
};

@interface WebCertificate : NSObject
{
    void *_certificate;   /* GTlsCertificate, owned */
}

/* The names as RFC 4514 strings ("CN=example.org,O=Example Inc,C=US"). */
- (NSString *)subjectName;
- (NSString *)issuerName;
/* One attribute of the subject or issuer name ("CN", "O", ...), or nil. */
- (NSString *)subjectAttribute:(NSString *)attribute;
- (NSString *)issuerAttribute:(NSString *)attribute;
- (NSDate *)notValidBefore;
- (NSDate *)notValidAfter;
/* The site names it is for (subjectAltName DNS entries). */
- (NSArray *)DNSNames;
- (NSData *)DERData;
/* The SHA-256 fingerprint of the DER data, as colon-separated hex pairs. */
- (NSString *)SHA256Fingerprint;
/* The certificate that signed this one, or nil at the top of the chain. */
- (WebCertificate *)issuer;
/* Whether an authority vouched for the organization behind the site, not
 * only for its name (an organization or extended validation policy). */
- (BOOL)isOrganizationValidated;

@end
