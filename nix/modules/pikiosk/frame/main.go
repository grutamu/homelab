// pikiosk-frame shows Immich photos on the display without a browser. It draws
// each picture once into a KMS framebuffer; the display hardware does the rest.
//
// It reads immich-kiosk's own config.yaml and env file, so switching between
// `frame` and `immich` mode needs no second configuration.
package main

import (
	"flag"
	"image"
	"image/draw"
	"log"
	"net/http"
	"runtime/debug"
	"strings"
	"time"
)

const (
	displayWait = time.Minute      // for HDMI to come up before giving up
	retryAfter  = 15 * time.Second // when Immich can't be reached
)

func main() {
	config := flag.String("config", "/etc/immich-kiosk/config.yaml", "immich-kiosk config file")
	env := flag.String("env", "/etc/immich-kiosk/env", "file with KIOSK_IMMICH_URL and KIOSK_IMMICH_API_KEY")
	flag.Parse()
	log.SetFlags(0) // the journal adds timestamps
	// One photo is a few MB; hand memory back instead of keeping a big heap.
	debug.SetGCPercent(25)
	debug.SetMemoryLimit(20 << 20)

	set, err := readSettings(*config)
	if err != nil {
		log.Fatal(err)
	}
	if len(set.ignored) > 0 {
		log.Printf("settings frame mode does not support, ignored: %s", strings.Join(set.ignored, "; "))
	}
	url, key, err := readEnv(*env)
	if err != nil {
		log.Fatal(err)
	}
	im := &immich{base: url, key: key, albums: set.albums, archived: set.showArchived, client: http.Client{
		Timeout: 45 * time.Second, Transport: newTransport(5 * time.Second)}}

	var scr *screen
	for start := time.Now(); ; time.Sleep(5 * time.Second) {
		if scr, err = openScreen(); err == nil {
			break
		}
		if time.Since(start) > displayWait {
			log.Fatalf("no usable display: %v", err)
		}
	}
	p, err := newPainter(set, scr.h)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("display %dx%d, %d album(s), new photo every %v", scr.w, scr.h, len(set.albums), set.every)
	run(p, im, image.Rect(0, 0, scr.w, scr.h), scr.show)
}

// run redraws the clock on every minute and swaps in a new photo when one is
// due. Photos are prepared in the background, so a slow or unreachable Immich
// leaves the current photo up with a clock that still tells the time.
func run(p *painter, im *immich, size image.Rectangle, show func(*image.RGBA)) {
	shown, next := image.NewRGBA(size), image.NewRGBA(size)
	draw.Draw(shown, size, image.Black, image.Point{}, draw.Src)
	result := make(chan error, 1)
	prepare := func(c *image.RGBA, wait time.Duration) {
		time.Sleep(wait)
		err := p.photo(c, im)
		debug.FreeOSMemory()
		result <- err
	}
	go prepare(next, 0)

	ready, failing, first := false, false, true
	every := int(p.set.every / time.Minute)
	minutes := every // so the first photo is due at once
	swap := func() {
		shown, next = next, shown
		ready, minutes = false, 0
		go prepare(next, 0)
	}
	for {
		now := time.Now()
		// Recomputed from the wall clock each time: the Pi has no RTC, and NTP
		// moves the time by minutes shortly after boot.
		minute := time.NewTimer(now.Truncate(time.Minute).Add(time.Minute).Sub(now))
		select {
		case err := <-result:
			minute.Stop()
			if err != nil {
				if !failing {
					log.Printf("can't get a new photo, retrying: %v", err)
				}
				failing = true
				go prepare(next, retryAfter)
				continue
			}
			if failing {
				log.Print("photos are coming through again")
			}
			ready, failing = true, false
			if first {
				log.Print("first photo ready")
				first = false
			}
			if minutes < every {
				continue // shown when due, on the minute
			}
		case <-minute.C:
			minutes++
		}
		if ready && minutes >= every {
			swap()
		}
		p.withClock(shown, time.Now(), show)
	}
}
