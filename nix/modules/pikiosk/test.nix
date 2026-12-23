# VM test of the kiosk module against a fake Immich and a real MQTT broker:
#   nix build .#checks.x86_64-linux.pikiosk
# The Pi-only parts (vendor kernel, wifi, hardware decoding) are not covered.
{ pkgs }:
let
  fakeImmich = pkgs.writeText "immich.py" ''
    import http.server, json, pathlib
    photo = pathlib.Path("/etc/photo.jpg").read_bytes()
    class H(http.server.BaseHTTPRequestHandler):
        def reply(self, body, kind="application/json"):
            self.send_response(200 if self.headers.get("x-api-key") == "key" or "ping" in self.path else 401)
            self.send_header("Content-Type", kind)
            self.end_headers()
            self.wfile.write(body)
        def do_GET(self):
            if "/thumbnail" in self.path:
                self.reply(photo, "image/jpeg")
            else:
                self.reply(json.dumps({"albumName": "Test album", "assetCount": 5}).encode())
        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            self.reply(json.dumps([{"id": "p%d" % i, "localDateTime": "2026-01-02T03:04:05Z",
                "exifInfo": {"exifImageWidth": 1600, "exifImageHeight": 1200, "city": "Testville"}} for i in range(5)]).encode())
    http.server.HTTPServer(("", 2283), H).serve_forever()
  '';
  photo = pkgs.runCommand "photo.jpg" { nativeBuildInputs = [ pkgs.imagemagick ]; } ''
    magick -size 1600x1200 gradient:red-blue -sampling-factor 4:2:0 JPEG:$out
  '';
  video = pkgs.runCommand "video.mp4" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
    ffmpeg -f lavfi -i testsrc=size=1280x720:rate=30:duration=20 -pix_fmt yuv420p -c:v libx264 $out
  '';
  mosquitto = pkgs.writeText "mosquitto" ''
    -h server
    -p 1883
    -u kiosk
    -P secret
  '';
in
pkgs.testers.runNixOSTest {
  name = "pikiosk";

  nodes.server = {
    environment.etc."photo.jpg".source = photo;
    environment.systemPackages = [ pkgs.mosquitto ];
    networking.firewall.enable = false;
    systemd.services.immich = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${fakeImmich}";
    };
    services.mosquitto = {
      enable = true;
      listeners = [
        {
          users.kiosk = {
            password = "secret";
            acl = [ "readwrite #" ];
          };
        }
      ];
    };
  };

  nodes.kiosk =
    { nodes, ... }:
    {
      imports = [ ./. ];
      networking.defaultGateway = nodes.server.networking.primaryIPAddress;
      environment.etc = {
        "kiosk/config.yaml".text = ''
          show_time: true
          show_album_name: true
          show_image_location: true
          albums:
            - 0b1c2d3e-0000-4000-8000-000000000001
        '';
        "kiosk/env".text = ''
          KIOSK_IMMICH_URL=http://server:2283
          KIOSK_IMMICH_API_KEY=key
        '';
        "mqtt/mosquitto_pub".source = mosquitto;
        "mqtt/mosquitto_sub".source = mosquitto;
        "video.mp4".source = video;
      };
      environment.systemPackages = [ pkgs.mpv ];
      services.prometheus.exporters.node.enable = true;
      homelab.pikiosk = {
        enable = true;
        connector = "Virtual-1";
        frameConfigFile = "/etc/kiosk/config.yaml";
        frameEnvFile = "/etc/kiosk/env";
        mqttConfigDir = "/etc/mqtt";
        mpvArgs = [
          "--no-config"
          "--vo=drm"
          "--no-terminal"
        ];
      };
    };

  testScript = ''
    MQTT = "-h server -u kiosk -P secret"

    def retained(topic, value):
        server.wait_until_succeeds(f"test \"$(mosquitto_sub {MQTT.replace('server', 'localhost')} -t {topic} -C 1 -W 5)\" = '{value}'", timeout=60)

    def send(topic, value):
        server.succeed(f"mosquitto_pub {MQTT.replace('server', 'localhost')} -t {topic} -m '{value}'")

    def journal(unit, text):
        kiosk.wait_until_succeeds(f"journalctl -b -u {unit} | grep -F '{text}'", timeout=120)

    server.wait_for_unit("mosquitto.service")
    server.wait_for_unit("immich.service")
    kiosk.succeed("date -s '2026-12-23 12:00:00'")
    kiosk.succeed("systemctl start pikiosk-schedule")

    with subtest("photos are on the display, without root"):
        journal("pikiosk-player", "first photo ready")
        kiosk.succeed("test \"$(ps -o user= -p $(pgrep -x pikiosk-frame))\" = pikiosk")
        # No screenshot: QEMU's display driver only shows frames that are flushed
        # explicitly, which the Pi's does not need and pikiosk-frame does not do.

    with subtest("Home Assistant sees the kiosk"):
        retained("pikiosk/display/availability", "online")
        retained("pikiosk/display/state", "ON")
        retained("pikiosk/mode/state", "Photos")
        for entity in ["switch/pikiosk_display", "select/pikiosk_mode", "text/pikiosk_youtube_url"]:
            server.succeed(f"mosquitto_sub -h localhost -u kiosk -P secret -t homeassistant/{entity}/config -C 1 -W 5 | ${pkgs.jq}/bin/jq -e .unique_id")
        kiosk.fail("ps axww | grep -v grep | grep -F secret")

    with subtest("the display switches off and on, and a restart keeps it off"):
        send("pikiosk/display/set", "OFF")
        retained("pikiosk/display/state", "OFF")
        kiosk.fail("systemctl is-active pikiosk-player")
        kiosk.succeed("systemctl start pikiosk-metrics; grep -x 'pikiosk_display_on 0' /var/lib/node_exporter/textfile_collector/pikiosk.prom")
        kiosk.succeed("grep -x 'pikiosk_picture_on_screen 0' /var/lib/node_exporter/textfile_collector/pikiosk.prom")
        kiosk.succeed("grep -qx disconnected /sys/class/drm/card*-Virtual-1/status")
        kiosk.succeed("systemctl start pikiosk-player")
        kiosk.fail("systemctl is-active pikiosk-player")
        send("pikiosk/display/set", "ON")
        retained("pikiosk/display/state", "ON")
        kiosk.wait_for_unit("pikiosk-player")

    with subtest("night and morning"):
        kiosk.succeed("date -s '2026-12-23 21:59:55'")
        retained("pikiosk/display/state", "OFF")
        kiosk.succeed("date -s '2026-12-24 06:59:55'")
        retained("pikiosk/display/state", "ON")

    with subtest("YouTube needs a valid link, and falls back to photos"):
        send("pikiosk/mode/set", "YouTube")
        retained("pikiosk/mode/state", "YouTube")
        journal("pikiosk-player", "no link is set")
        send("pikiosk/youtube_url/set", "https://evil.example/x")
        journal("pikiosk-mqtt", "not a YouTube URL")
        kiosk.fail("test -e /var/lib/pikiosk/youtube-url")
        send("pikiosk/youtube_url/set", "https://www.youtube.com/@some_Channel-1/live")
        retained("pikiosk/youtube_url/state", "https://www.youtube.com/@some_Channel-1/live")
        journal("pikiosk-player", "the stream keeps failing")
        kiosk.wait_until_succeeds("pgrep -x pikiosk-frame")
        send("pikiosk/mode/set", "Photos")
        retained("pikiosk/mode/state", "Photos")

    with subtest("mpv can draw to the display as the kiosk user"):
        kiosk.succeed("systemctl stop pikiosk-player")
        kiosk.succeed("systemd-run -u mpvtest -p User=pikiosk mpv --no-config --vo=drm --no-terminal --loop /etc/video.mp4")
        kiosk.sleep(6)
        kiosk.succeed("systemctl is-active mpvtest")
        kiosk.succeed("systemctl start pikiosk-metrics; grep -x 'pikiosk_mpv_running 1' /var/lib/node_exporter/textfile_collector/pikiosk.prom")
        kiosk.screenshot("video")
        kiosk.succeed("systemctl stop mpvtest; systemctl start pikiosk-player")

    with subtest("the bridge says it is back after the broker drops it"):
        server.succeed("systemctl restart mosquitto")
        retained("pikiosk/display/availability", "online")

    with subtest("metrics reach Prometheus"):
        kiosk.wait_until_succeeds("pgrep -x pikiosk-frame")
        kiosk.succeed("systemctl start pikiosk-metrics pikiosk-netwatch")
        out = kiosk.succeed("curl -sf localhost:9100/metrics | grep ^pikiosk_")
        print(out)
        for line in ["pikiosk_frame_running 1", "pikiosk_display_on 1", "pikiosk_picture_on_screen 1", "pikiosk_net_up 1", "pikiosk_net_immich_reachable 1", 'pikiosk_mode{mode="frame"} 1']:
            assert line in out, line
        kiosk.succeed("curl -sf localhost:9100/metrics | grep -x 'node_textfile_scrape_error 0'")

    with subtest("a dead network ends in one reboot, not a loop"):
        server.block()
        for _ in range(7):
            kiosk.succeed("systemctl start pikiosk-netwatch")
        kiosk.succeed("grep -x 7 /var/lib/pikiosk-netwatch/consecutive_failures")
        kiosk.succeed("systemctl start --no-block pikiosk-netwatch")
        kiosk.wait_for_shutdown()
        kiosk.start()
        kiosk.wait_for_unit("multi-user.target")
        kiosk.succeed("test $(wc -l < /var/lib/pikiosk-netwatch/reboot_history) = 1")
        kiosk.succeed("echo 7 > /var/lib/pikiosk-netwatch/consecutive_failures; systemctl start pikiosk-netwatch")
        kiosk.succeed("grep -x 'pikiosk_net_watchdog_reboot_suppressed 1' /var/lib/node_exporter/textfile_collector/pikiosk_netwatch.prom")
  '';
}
