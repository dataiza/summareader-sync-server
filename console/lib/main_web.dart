import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:summareader_ui/summareader_ui.dart';
import 'package:web/web.dart' as web;

import 'screens/version.dart';
import 'screens/web_console.dart';

/// The key the page before this one kept its password under, kept so a
/// browser signed in to that page stays signed in to this one.
const _key = 'summareader-operator';

/// The server's own web page: the console's screens, built for the browser
/// and served by the server it manages.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final brightness =
      WidgetsBinding.instance.platformDispatcher.platformBrightness;
  Ar.use(brightness);

  runApp(
    MaterialApp(
      // MaterialApp sets the document's title from this.
      title: pageTitle,
      debugShowCheckedModeBanner: false,
      theme: Ar.themeData(brightness),
      home: Scaffold(
        backgroundColor: Ar.bg,
        body: WebConsole(
          client: http.Client(),
          // The page is served by the server it talks to, so wherever it was
          // loaded from is the server.
          base: Uri.base.replace(path: '/', query: '', fragment: ''),
          // Storage can be refused, by a private window or a setting. A
          // refusal reads as no session, so the idle check signs the page
          // out within half a minute, as the page before this one did.
          load: () {
            try {
              return web.window.localStorage.getItem(_key);
            } on Object {
              return null;
            }
          },
          save: (value) {
            try {
              if (value == null) {
                web.window.localStorage.removeItem(_key);
              } else {
                web.window.localStorage.setItem(_key, value);
              }
            } on Object {
              // Nothing kept; see load.
            }
          },
        ),
      ),
    ),
  );
}
