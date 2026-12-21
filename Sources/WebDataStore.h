/* WebDataStore - what websites keep on this computer: their cookies, their
 * storage and the cache of what they served. For showing it to the user and
 * removing it, site by site or cookie by cookie.
 *
 * Every WebView of the application shares the default store. Answers come
 * through completion handlers, called on the main thread from the run loop.
 */
#import <Foundation/Foundation.h>

/* What a site keeps, by kind. */
enum {
    WebDataTypeCookies = 1 << 0,
    /* Local and session storage, IndexedDB, service workers and their
     * caches, and the offline application cache. */
    WebDataTypeStorage = 1 << 1,
    WebDataTypeCache   = 1 << 2,   /* in memory and on disk */
    /* What tracking prevention knows of the site: how it is classified,
     * when it was used, and the storage access it was allowed. */
    WebDataTypeTracking = 1 << 3,
    WebDataTypeAll     = WebDataTypeCookies | WebDataTypeStorage | WebDataTypeCache
                       | WebDataTypeTracking
};
typedef NSUInteger WebDataTypes;

/* Everything of the kinds asked for that one site keeps. */
@interface WebDataRecord : NSObject
{
    void *_data;   /* WebKitWebsiteData */
}
/* The site, as WebKit groups it: its registrable domain (example.co.uk for
 * www.example.co.uk), or a host name or address where there is none. */
- (NSString *)displayName;
- (WebDataTypes)dataTypes;
/* Bytes on disk, of the kinds that WebKit can measure; 0 when unknown. */
- (unsigned long long)size;
@end

@interface WebDataStore : NSObject

+ (WebDataStore *)defaultDataStore;

/* One record per site that keeps anything of the given kinds. */
- (void)fetchDataRecordsOfTypes:(WebDataTypes)types
              completionHandler:(void (^)(NSArray *records))handler;
/* Removes the given kinds of what these sites keep. With no records the
 * handler is called before this returns. */
- (void)removeDataOfTypes:(WebDataTypes)types
           forDataRecords:(NSArray *)records
        completionHandler:(void (^)(void))handler;

/* Every cookie, as NSHTTPCookie (with HTTPOnly set for those pages' scripts
 * cannot read). */
- (void)getAllCookies:(void (^)(NSArray *cookies))handler;
/* Removes the cookie with this one's name, domain and path. */
- (void)deleteCookie:(NSHTTPCookie *)cookie completionHandler:(void (^)(void))handler;

@end
