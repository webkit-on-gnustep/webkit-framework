/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* Loaded by WebKit into every web process (not into the application): adds
 * the headers the application asked for (+[WebView
 * setAdditionalRequestHeaders:]) to every request a page makes. WebKit has
 * no API for that in the UI process; the web process sees each request
 * before it goes out. The headers arrive with the process's start and,
 * when they change, as a message to every running web process. */
#include <wpe/webkit-web-process-extension.h>
#include <libsoup/soup.h>

static GHashTable *sHeaders;   /* name -> value */

static void setHeaders(GVariant *headers)
{
    GVariantIter iter;
    const char *name, *value;

    g_hash_table_remove_all(sHeaders);
    if (!headers || !g_variant_is_of_type(headers, G_VARIANT_TYPE("a{ss}")))
        return;
    g_variant_iter_init(&iter, headers);
    while (g_variant_iter_next(&iter, "{&s&s}", &name, &value))
        g_hash_table_insert(sHeaders, g_strdup(name), g_strdup(value));
}

static gboolean onSendRequest(WebKitWebPage *page, WebKitURIRequest *request,
                              WebKitURIResponse *redirect, gpointer data)
{
    SoupMessageHeaders *headers = webkit_uri_request_get_http_headers(request);
    GHashTableIter iter;
    gpointer name, value;

    (void)page; (void)redirect; (void)data;
    /* Only HTTP requests have headers. */
    if (!headers)
        return FALSE;
    g_hash_table_iter_init(&iter, sHeaders);
    while (g_hash_table_iter_next(&iter, &name, &value))
        soup_message_headers_replace(headers, name, value);
    return FALSE;
}

static void onPageCreated(WebKitWebProcessExtension *extension, WebKitWebPage *page, gpointer data)
{
    (void)extension; (void)data;
    g_signal_connect(page, "send-request", G_CALLBACK(onSendRequest), NULL);
}

static void onMessage(WebKitWebProcessExtension *extension, WebKitUserMessage *message, gpointer data)
{
    (void)extension; (void)data;
    if (g_strcmp0(webkit_user_message_get_name(message), "GSWebRequestHeaders") == 0)
        setHeaders(webkit_user_message_get_parameters(message));
}

G_MODULE_EXPORT void
webkit_web_process_extension_initialize_with_user_data(WebKitWebProcessExtension *extension,
                                                       const GVariant *userData)
{
    sHeaders = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
    setHeaders((GVariant *)userData);
    g_signal_connect(extension, "page-created", G_CALLBACK(onPageCreated), NULL);
    g_signal_connect(extension, "user-message-received", G_CALLBACK(onMessage), NULL);
}
