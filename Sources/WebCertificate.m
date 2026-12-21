#import "WebCertificateInternal.h"
#include <gio/gio.h>
#include <string.h>

#define CERT ((GTlsCertificate *)_certificate)

/* The value of attribute in an RFC 4514 name, whose values may hold
 * backslash-escaped commas and other specials. */
static NSString *attributeOfName(NSString *name, NSString *attribute)
{
    NSMutableString *key = [NSMutableString string], *value = [NSMutableString string];
    BOOL inValue = NO, escaped = NO;
    NSUInteger i, n = [name length];

    for (i = 0; i <= n; i++) {
        unichar c = i < n ? [name characterAtIndex:i] : ',';
        if (escaped) {
            [value appendFormat:@"%C", c];
            escaped = NO;
        } else if (c == '\\' && inValue) {
            escaped = YES;
        } else if ((c == ',' || c == '+') && inValue) {
            if ([[key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                    caseInsensitiveCompare:attribute] == NSOrderedSame)
                return [[value copy] autorelease];
            [key setString:@""];
            [value setString:@""];
            inValue = NO;
        } else if (c == '=' && !inValue) {
            inValue = YES;
        } else {
            [(inValue ? value : key) appendFormat:@"%C", c];
        }
    }
    return nil;
}

static NSDate *dateOf(GDateTime *t)
{
    if (!t)
        return nil;
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)g_date_time_to_unix(t)];
    g_date_time_unref(t);
    return d;
}

static NSString *stringOf(gchar *s)
{
    if (!s)
        return nil;
    NSString *r = [NSString stringWithUTF8String:s];
    g_free(s);
    return r;
}

@implementation WebCertificate

+ (WebCertificate *)_certificateWithTLSCertificate:(void *)certificate
{
    if (!certificate)
        return nil;
    WebCertificate *c = [[[self alloc] init] autorelease];
    c->_certificate = g_object_ref(certificate);
    return c;
}

- (void *)_tlsCertificate
{
    return _certificate;
}

- (void)dealloc
{
    if (_certificate)
        g_object_unref(_certificate);
    [super dealloc];
}

- (BOOL)isEqual:(id)other
{
    return [other isKindOfClass:[WebCertificate class]]
        && g_tls_certificate_is_same(CERT, ((WebCertificate *)other)->_certificate);
}

- (NSUInteger)hash
{
    return [[self DERData] hash];
}

- (NSString *)subjectName
{
    return stringOf(g_tls_certificate_get_subject_name(CERT));
}

- (NSString *)issuerName
{
    return stringOf(g_tls_certificate_get_issuer_name(CERT));
}

- (NSString *)subjectAttribute:(NSString *)attribute
{
    return attributeOfName([self subjectName], attribute);
}

- (NSString *)issuerAttribute:(NSString *)attribute
{
    return attributeOfName([self issuerName], attribute);
}

- (NSDate *)notValidBefore
{
    return dateOf(g_tls_certificate_get_not_valid_before(CERT));
}

- (NSDate *)notValidAfter
{
    return dateOf(g_tls_certificate_get_not_valid_after(CERT));
}

- (NSArray *)DNSNames
{
    NSMutableArray *names = [NSMutableArray array];
    GPtrArray *dns = g_tls_certificate_get_dns_names(CERT);
    guint i;

    if (!dns)
        return names;
    for (i = 0; i < dns->len; i++) {
        gsize len = 0;
        const char *bytes = g_bytes_get_data(g_ptr_array_index(dns, i), &len);
        NSString *name = [[[NSString alloc] initWithBytes:bytes length:len
                                                 encoding:NSUTF8StringEncoding] autorelease];
        if (name)
            [names addObject:name];
    }
    g_ptr_array_unref(dns);
    return names;
}

- (NSData *)DERData
{
    GByteArray *der = NULL;
    g_object_get(CERT, "certificate", &der, NULL);
    if (!der)
        return nil;
    NSData *d = [NSData dataWithBytes:der->data length:der->len];
    g_byte_array_unref(der);
    return d;
}

- (NSString *)SHA256Fingerprint
{
    NSData *der = [self DERData];
    gchar *hex = g_compute_checksum_for_data(G_CHECKSUM_SHA256, [der bytes], [der length]);
    NSMutableString *pairs = [NSMutableString string];
    size_t i, n = hex ? strlen(hex) : 0;

    for (i = 0; i + 1 < n; i += 2)
        [pairs appendFormat:@"%@%c%c", i ? @":" : @"", g_ascii_toupper(hex[i]),
                                       g_ascii_toupper(hex[i + 1])];
    g_free(hex);
    return pairs;
}

- (WebCertificate *)issuer
{
    return [WebCertificate _certificateWithTLSCertificate:g_tls_certificate_get_issuer(CERT)];
}

/* The CA/Browser Forum's policy identifiers, DER-encoded as they appear in
 * the certificate policies extension: organization validated
 * (2.23.140.1.2.2) and extended validation (2.23.140.1.1). */
- (BOOL)isOrganizationValidated
{
    static const unsigned char ov[] = { 0x06, 0x06, 0x67, 0x81, 0x0c, 0x01, 0x02, 0x02 };
    static const unsigned char ev[] = { 0x06, 0x05, 0x67, 0x81, 0x0c, 0x01, 0x01 };
    NSData *der = [self DERData];
    const unsigned char *b = [der bytes];
    NSUInteger n = [der length], i;

    for (i = 0; i < n; i++) {
        if ((i + sizeof(ov) <= n && !memcmp(b + i, ov, sizeof(ov)))
            || (i + sizeof(ev) <= n && !memcmp(b + i, ev, sizeof(ev))))
            return YES;
    }
    return NO;
}

@end
