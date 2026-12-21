#import "WebDataStore.h"
#include <wpe/webkit.h>
#include <libsoup/soup.h>
#include <Block.h>

static WebKitWebsiteDataTypes webKitTypes(WebDataTypes types)
{
    int t = 0;

    if (types & WebDataTypeCookies) {
        t |= WEBKIT_WEBSITE_DATA_COOKIES;
    }
    if (types & WebDataTypeStorage) {
        t |= WEBKIT_WEBSITE_DATA_LOCAL_STORAGE | WEBKIT_WEBSITE_DATA_SESSION_STORAGE
           | WEBKIT_WEBSITE_DATA_INDEXEDDB_DATABASES | WEBKIT_WEBSITE_DATA_SERVICE_WORKER_REGISTRATIONS
           | WEBKIT_WEBSITE_DATA_DOM_CACHE | WEBKIT_WEBSITE_DATA_OFFLINE_APPLICATION_CACHE;
    }
    if (types & WebDataTypeCache) {
        t |= WEBKIT_WEBSITE_DATA_MEMORY_CACHE | WEBKIT_WEBSITE_DATA_DISK_CACHE;
    }
    if (types & WebDataTypeTracking) {
        t |= WEBKIT_WEBSITE_DATA_ITP;
    }
    return (WebKitWebsiteDataTypes)t;
}

static WebDataTypes typesFromWebKit(WebKitWebsiteDataTypes t)
{
    WebDataTypes types = 0;

    if (t & webKitTypes(WebDataTypeCookies)) {
        types |= WebDataTypeCookies;
    }
    if (t & webKitTypes(WebDataTypeStorage)) {
        types |= WebDataTypeStorage;
    }
    if (t & webKitTypes(WebDataTypeCache)) {
        types |= WebDataTypeCache;
    }
    if (t & webKitTypes(WebDataTypeTracking)) {
        types |= WebDataTypeTracking;
    }
    return types;
}

/* In WebView.m: the cookie file in place and WebKit's answers delivered,
   which until the first view is made nothing else sees to. */
extern void GSWebSetUpNetworkSession(void);

static WebKitWebsiteDataManager *manager(void)
{
    GSWebSetUpNetworkSession();
    return webkit_network_session_get_website_data_manager(webkit_network_session_get_default());
}

static WebKitCookieManager *cookieManager(void)
{
    GSWebSetUpNetworkSession();
    return webkit_network_session_get_cookie_manager(webkit_network_session_get_default());
}

@interface WebDataRecord (GSPrivate)
- (id)_initWithData:(WebKitWebsiteData *)data;
- (WebKitWebsiteData *)_data;
@end

@implementation WebDataRecord

- (id)_initWithData:(WebKitWebsiteData *)data
{
    if ((self = [super init])) {
        _data = webkit_website_data_ref(data);
    }
    return self;
}

- (void)dealloc
{
    webkit_website_data_unref(_data);
    [super dealloc];
}

- (WebKitWebsiteData *)_data
{
    return _data;
}

- (NSString *)displayName
{
    return [NSString stringWithUTF8String:webkit_website_data_get_name(_data)];
}

- (WebDataTypes)dataTypes
{
    return typesFromWebKit(webkit_website_data_get_types(_data));
}

- (unsigned long long)size
{
    return webkit_website_data_get_size(_data, WEBKIT_WEBSITE_DATA_ALL);
}

- (NSString *)description
{
    return [NSString stringWithFormat:@"<WebDataRecord %@ types=%lu size=%llu>",
               [self displayName], (unsigned long)[self dataTypes], [self size]];
}

@end

/* The handler of a call in flight, copied: WebKit answers later. */
typedef struct {
    id handler;
} GSDataCall;

static GSDataCall *newCall(id handler)
{
    GSDataCall *call = malloc(sizeof(GSDataCall));

    call->handler = handler ? Block_copy(handler) : nil;
    return call;
}

static void onFetched(GObject *source, GAsyncResult *result, gpointer data)
{
    GSDataCall *call = data;
    GError *error = NULL;
    GList *list = webkit_website_data_manager_fetch_finish(WEBKIT_WEBSITE_DATA_MANAGER(source),
                                                           result, &error);
    NSMutableArray *records = [NSMutableArray array];
    void (^handler)(NSArray *) = call->handler;

    if (error) {
        NSLog(@"WebDataStore: fetching website data failed: %s", error->message);
        g_error_free(error);
    }
    for (GList *l = list; l; l = l->next) {
        WebDataRecord *r = [[WebDataRecord alloc] _initWithData:l->data];
        [records addObject:r];
        [r release];
    }
    g_list_free_full(list, (GDestroyNotify)webkit_website_data_unref);
    if (handler) {
        handler(records);
        Block_release(handler);
    }
    free(call);
}

static void onRemoved(GObject *source, GAsyncResult *result, gpointer data)
{
    GSDataCall *call = data;
    GError *error = NULL;
    void (^handler)(void) = call->handler;

    if (!webkit_website_data_manager_remove_finish(WEBKIT_WEBSITE_DATA_MANAGER(source),
                                                   result, &error)) {
        NSLog(@"WebDataStore: removing website data failed: %s",
              error ? error->message : "unknown error");
        g_clear_error(&error);
    }
    if (handler) {
        handler();
        Block_release(handler);
    }
    free(call);
}

static NSHTTPCookie *cookieFromSoup(SoupCookie *c)
{
    NSMutableDictionary *p = [NSMutableDictionary dictionary];
    GDateTime *expires = soup_cookie_get_expires(c);

    [p setObject:[NSString stringWithUTF8String:soup_cookie_get_name(c)] forKey:NSHTTPCookieName];
    [p setObject:[NSString stringWithUTF8String:soup_cookie_get_value(c)] forKey:NSHTTPCookieValue];
    [p setObject:[NSString stringWithUTF8String:soup_cookie_get_domain(c)] forKey:NSHTTPCookieDomain];
    [p setObject:[NSString stringWithUTF8String:soup_cookie_get_path(c)] forKey:NSHTTPCookiePath];
    if (expires) {
        [p setObject:[NSDate dateWithTimeIntervalSince1970:g_date_time_to_unix(expires)]
              forKey:NSHTTPCookieExpires];
    } else {
        [p setObject:@"TRUE" forKey:NSHTTPCookieDiscard];
    }
    if (soup_cookie_get_secure(c)) {
        [p setObject:@"TRUE" forKey:NSHTTPCookieSecure];
    }
    if (soup_cookie_get_http_only(c)) {
        /* NSHTTPCookie has no public key for it; GNUstep's own is this. */
        [p setObject:@"TRUE" forKey:@"HTTPOnly"];
    }
    return [NSHTTPCookie cookieWithProperties:p];
}

static void onCookies(GObject *source, GAsyncResult *result, gpointer data)
{
    GSDataCall *call = data;
    GError *error = NULL;
    GList *list = webkit_cookie_manager_get_all_cookies_finish(WEBKIT_COOKIE_MANAGER(source),
                                                               result, &error);
    NSMutableArray *cookies = [NSMutableArray array];
    void (^handler)(NSArray *) = call->handler;

    if (error) {
        NSLog(@"WebDataStore: reading cookies failed: %s", error->message);
        g_error_free(error);
    }
    for (GList *l = list; l; l = l->next) {
        NSHTTPCookie *c = cookieFromSoup(l->data);
        /* A cookie NSHTTPCookie refuses (no domain) cannot be shown or
           deleted by name either. */
        if (c) {
            [cookies addObject:c];
        }
    }
    g_list_free_full(list, (GDestroyNotify)soup_cookie_free);
    if (handler) {
        handler(cookies);
        Block_release(handler);
    }
    free(call);
}

static void onCookieDeleted(GObject *source, GAsyncResult *result, gpointer data)
{
    GSDataCall *call = data;
    GError *error = NULL;
    void (^handler)(void) = call->handler;

    if (!webkit_cookie_manager_delete_cookie_finish(WEBKIT_COOKIE_MANAGER(source), result, &error)) {
        NSLog(@"WebDataStore: deleting a cookie failed: %s", error ? error->message : "unknown error");
        g_clear_error(&error);
    }
    if (handler) {
        handler();
        Block_release(handler);
    }
    free(call);
}

@implementation WebDataStore

+ (WebDataStore *)defaultDataStore
{
    static WebDataStore *store;

    if (!store) {
        store = [[WebDataStore alloc] init];
    }
    return store;
}

- (void)fetchDataRecordsOfTypes:(WebDataTypes)types
              completionHandler:(void (^)(NSArray *records))handler
{
    webkit_website_data_manager_fetch(manager(), webKitTypes(types), NULL, onFetched,
                                      newCall(handler));
}

- (void)removeDataOfTypes:(WebDataTypes)types
           forDataRecords:(NSArray *)records
        completionHandler:(void (^)(void))handler
{
    GList *list = NULL;

    /* WebKit refuses an empty list and then never answers. */
    if (![records count]) {
        if (handler) {
            handler();
        }
        return;
    }
    for (WebDataRecord *r in records) {
        list = g_list_prepend(list, [r _data]);
    }
    webkit_website_data_manager_remove(manager(), webKitTypes(types), list, NULL, onRemoved,
                                       newCall(handler));
    g_list_free(list);
}

- (void)getAllCookies:(void (^)(NSArray *cookies))handler
{
    webkit_cookie_manager_get_all_cookies(cookieManager(), NULL, onCookies, newCall(handler));
}

- (void)deleteCookie:(NSHTTPCookie *)cookie completionHandler:(void (^)(void))handler
{
    /* WebKit finds the cookie to delete by name, domain and path. */
    SoupCookie *c = soup_cookie_new([[cookie name] UTF8String], [[cookie value] UTF8String],
                                    [[cookie domain] UTF8String], [[cookie path] UTF8String], -1);

    webkit_cookie_manager_delete_cookie(cookieManager(), c, NULL, onCookieDeleted, newCall(handler));
    soup_cookie_free(c);
}

@end
