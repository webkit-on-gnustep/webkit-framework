/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#import "GSWebNotification.h"

#include <gio/gio.h>
#include <string.h>

#define NOTIFICATIONS_NAME  "org.freedesktop.Notifications"
#define NOTIFICATIONS_PATH  "/org/freedesktop/Notifications"

static GDBusConnection *bus;
/* The server's id of each notification shown -> its WebKitNotification
 * (a reference), so its answers can be passed back to the page. */
static GHashTable *shown;

static void closeOnDesktop(WebKitNotification *notification, gpointer data)
{
    guint32 id = GPOINTER_TO_UINT(data);
    (void)notification;
    g_dbus_connection_call(bus, NOTIFICATIONS_NAME, NOTIFICATIONS_PATH, NOTIFICATIONS_NAME,
                           "CloseNotification", g_variant_new("(u)", id), NULL,
                           G_DBUS_CALL_FLAGS_NONE, -1, NULL, NULL, NULL);
}

static void forget(guint32 id)
{
    WebKitNotification *notification = g_hash_table_lookup(shown, GUINT_TO_POINTER(id));
    if (!notification)
        return;
    g_signal_handlers_disconnect_by_func(notification, closeOnDesktop, GUINT_TO_POINTER(id));
    g_hash_table_remove(shown, GUINT_TO_POINTER(id));
}

static void onServerSignal(GDBusConnection *connection, const gchar *sender, const gchar *path,
                           const gchar *interface, const gchar *signal, GVariant *parameters,
                           gpointer data)
{
    guint32 id;
    (void)connection; (void)sender; (void)path; (void)interface; (void)data;
    if (!strcmp(signal, "ActionInvoked")) {
        const gchar *action;
        g_variant_get(parameters, "(u&s)", &id, &action);
        WebKitNotification *notification = g_hash_table_lookup(shown, GUINT_TO_POINTER(id));
        if (notification && !strcmp(action, "default"))
            webkit_notification_clicked(notification);
    } else if (!strcmp(signal, "NotificationClosed")) {
        g_variant_get(parameters, "(uu)", &id, NULL);
        forget(id);
    }
}

static void onShown(GObject *source, GAsyncResult *result, gpointer data)
{
    WebKitNotification *notification = data;
    GError *error = NULL;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
    if (!reply) {
        NSLog(@"WebView: the notification server did not show a notification: %s",
              error->message);
        g_error_free(error);
        g_object_unref(notification);
        return;
    }
    guint32 id;
    g_variant_get(reply, "(u)", &id);
    g_variant_unref(reply);
    g_hash_table_replace(shown, GUINT_TO_POINTER(id), notification);   /* takes the reference */
    g_signal_connect(notification, "closed", G_CALLBACK(closeOnDesktop), GUINT_TO_POINTER(id));
}

void GSWebShowNotification(WebKitNotification *notification, NSString *site)
{
    if (!bus) {
        GError *error = NULL;
        bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
        if (!bus) {
            NSLog(@"WebView: no session bus for notifications: %s", error->message);
            g_error_free(error);
            return;
        }
        shown = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL, g_object_unref);
        g_dbus_connection_signal_subscribe(bus, NULL, NOTIFICATIONS_NAME, NULL, NOTIFICATIONS_PATH,
                                           NULL, G_DBUS_SIGNAL_FLAGS_NONE, onServerSignal,
                                           NULL, NULL);
    }

    NSString *body = [NSString stringWithUTF8String:webkit_notification_get_body(notification)];
    if ([site length])
        body = [body length] ? [NSString stringWithFormat:@"%@\n%@", site, body] : site;
    const gchar *actions[] = { "default", "Open", NULL };
    GVariantBuilder hints;
    g_variant_builder_init(&hints, G_VARIANT_TYPE("a{sv}"));
    g_dbus_connection_call(bus, NOTIFICATIONS_NAME, NOTIFICATIONS_PATH, NOTIFICATIONS_NAME, "Notify",
                           g_variant_new("(susss^asa{sv}i)",
                                         [[[NSProcessInfo processInfo] processName] UTF8String],
                                         0u, "", webkit_notification_get_title(notification),
                                         [body UTF8String], actions, &hints, -1),
                           G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, -1, NULL,
                           onShown, g_object_ref(notification));
}
