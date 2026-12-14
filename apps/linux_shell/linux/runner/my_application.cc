#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <string.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  FlMethodChannel* links_channel;
  FlMethodChannel* notices_channel;
  gchar* pending_uri;
  gboolean links_ready;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void on_link_method(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (g_strcmp0(fl_method_call_get_name(call), "getInitialUri") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  self->links_ready = TRUE;
  g_autoptr(FlValue) uri = self->pending_uri
                               ? fl_value_new_string(self->pending_uri)
                               : fl_value_new_null();
  g_clear_pointer(&self->pending_uri, g_free);
  fl_method_call_respond_success(call, uri, nullptr);
}

static void on_notice_method(FlMethodChannel*, FlMethodCall* call,
                             gpointer user_data) {
  if (g_strcmp0(fl_method_call_get_name(call), "show") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* args = fl_method_call_get_args(call);
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    fl_method_call_respond_error(call, "invalid_notice", nullptr, nullptr, nullptr);
    return;
  }
  FlValue* id = fl_value_lookup_string(args, "id");
  FlValue* title = fl_value_lookup_string(args, "title");
  FlValue* body = fl_value_lookup_string(args, "body");
  if (!id || fl_value_get_type(id) != FL_VALUE_TYPE_STRING ||
      !title || fl_value_get_type(title) != FL_VALUE_TYPE_STRING ||
      !body || fl_value_get_type(body) != FL_VALUE_TYPE_STRING) {
    fl_method_call_respond_error(call, "invalid_notice", nullptr, nullptr, nullptr);
    return;
  }
  const gchar* notice_id = fl_value_get_string(id);
  g_autoptr(GNotification) notice = g_notification_new(fl_value_get_string(title));
  g_notification_set_body(notice, fl_value_get_string(body));
  g_notification_set_default_action_and_target(notice, "app.open-notice", "s",
                                               notice_id);
  g_application_send_notification(G_APPLICATION(user_data), notice_id, notice);
  fl_method_call_respond_success(call, nullptr, nullptr);
}

static void on_notice_open(GSimpleAction*, GVariant* parameter, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  g_application_activate(G_APPLICATION(self));
  if (self->notices_channel) {
    g_autoptr(FlValue) id = fl_value_new_string(g_variant_get_string(parameter, nullptr));
    fl_method_channel_invoke_method(self->notices_channel, "opened", id,
                                    nullptr, nullptr, nullptr);
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* existing =
      gtk_application_get_active_window(GTK_APPLICATION(application));
  if (existing != nullptr) {
    gtk_window_present(existing);
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "POKROV");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "POKROV");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  FlView* view = fl_view_new(project);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->links_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "space.pokrov/acquisition-links", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->links_channel, on_link_method,
                                            self, nullptr);
  self->notices_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "space.pokrov/client_notices", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->notices_channel, on_notice_method,
                                            self, nullptr);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// GApplication forwards launches from the browser to the running instance.
static gint my_application_command_line(GApplication* application,
                                        GApplicationCommandLine* command_line) {
  MyApplication* self = MY_APPLICATION(application);
  gint argc = 0;
  g_auto(GStrv) argv =
      g_application_command_line_get_arguments(command_line, &argc);
  if (argc > 2) return 1;
  if (argc == 2 && g_strcmp0(argv[1], "pokrov://open/") != 0) {
    const gchar* uri = argv[1];
    if (strlen(uri) > 512 ||
        !(g_str_has_prefix(uri, "pokrov://acquisition/continue?") ||
          g_str_has_prefix(uri, "pokrov://renew?code=") ||
          g_str_has_prefix(uri, "pokrov://renew/?code="))) {
      return 1;
    }
    if (self->links_ready) {
      g_autoptr(FlValue) value = fl_value_new_string(uri);
      fl_method_channel_invoke_method(self->links_channel, "uriChanged", value,
                                      nullptr, nullptr, nullptr);
    } else {
      g_free(self->pending_uri);
      self->pending_uri = g_strdup(uri);
    }
  }

  g_application_activate(application);
  return 0;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  g_autoptr(GSimpleAction) open =
      g_simple_action_new("open-notice", G_VARIANT_TYPE_STRING);
  g_signal_connect(open, "activate", G_CALLBACK(on_notice_open), application);
  g_action_map_add_action(G_ACTION_MAP(application), G_ACTION(open));
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_object(&self->links_channel);
  g_clear_object(&self->notices_channel);
  g_clear_pointer(&self->pending_uri, g_free);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_COMMAND_LINE, nullptr));
}
