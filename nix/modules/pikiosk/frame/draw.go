package main

import (
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"log"
	"strings"
	"time"

	"golang.org/x/image/font"
	"golang.org/x/image/font/gofont/gomedium"
	"golang.org/x/image/font/opentype"
	"golang.org/x/image/math/fixed"
)

// cover fills r with src, centre-cropped, averaging the source pixels behind
// each output pixel.
func cover(dst *image.RGBA, r image.Rectangle, src image.Image) error {
	var y []uint8
	var stride int
	chroma := func(int, int) (uint8, uint8) { return 128, 128 }
	b := src.Bounds()
	switch s := src.(type) {
	case *image.Gray:
		y, stride = s.Pix, s.Stride
	case *image.YCbCr:
		y, stride = s.Y, s.YStride
		chroma = func(px, py int) (uint8, uint8) {
			c := s.COffset(b.Min.X+px, b.Min.Y+py)
			return s.Cb[c], s.Cr[c]
		}
	default:
		return badPhoto{fmt.Errorf("unsupported pixel format %T", src)}
	}
	sw, sh, dw, dh := b.Dx(), b.Dy(), r.Dx(), r.Dy()
	if sw == 0 || sh == 0 {
		return badPhoto{errors.New("empty picture")}
	}
	// The largest crop of the source with r's shape.
	cw, ch := sw, sw*dh/dw
	if ch > sh {
		cw, ch = sh*dw/dh, sh
	}
	cw, ch = max(cw, 1), max(ch, 1)
	ox, oy := (sw-cw)/2, (sh-ch)/2
	for j := range dh {
		y0 := oy + ch*j/dh
		y1 := max(oy+ch*(j+1)/dh, y0+1)
		o := dst.PixOffset(r.Min.X, r.Min.Y+j)
		for i := range dw {
			x0 := ox + cw*i/dw
			x1 := max(ox+cw*(i+1)/dw, x0+1)
			sum := 0
			for row := y0; row < y1; row++ {
				for _, v := range y[row*stride+x0 : row*stride+x1] {
					sum += int(v)
				}
			}
			cb, cr := chroma((x0+x1)/2, (y0+y1)/2)
			p := dst.Pix[o : o+4 : o+4]
			p[0], p[1], p[2] = color.YCbCrToRGB(uint8(sum/((x1-x0)*(y1-y0))), cb, cr)
			p[3] = 255
			o += 4
		}
	}
	return nil
}

type painter struct {
	set                settings
	big, medium, small font.Face
}

func newPainter(s settings, height int) (*painter, error) {
	f, err := opentype.Parse(gomedium.TTF)
	if err != nil {
		return nil, err
	}
	p := &painter{set: s}
	for _, x := range []struct {
		face *font.Face
		size int
	}{{&p.big, 64}, {&p.medium, 24}, {&p.small, 16}} {
		*x.face, err = opentype.NewFace(f, &opentype.FaceOptions{Size: float64(x.size*height) / 600, DPI: 72, Hinting: font.HintingFull})
		if err != nil {
			return nil, err
		}
	}
	return p, nil
}

func text(dst draw.Image, f font.Face, s string, x, y int, right bool) {
	d := font.Drawer{Dst: dst, Face: f}
	if right {
		x -= d.MeasureString(s).Ceil()
	}
	d.Src, d.Dot = image.NewUniform(color.RGBA{A: 160}), fixed.P(x+2, y+2)
	d.DrawString(s)
	d.Src, d.Dot = image.White, fixed.P(x, y)
	d.DrawString(s)
}

func (p *painter) caption(a asset) (out []string) {
	if p.set.imgAlbum && a.album != "" {
		out = append(out, a.album)
	}
	if p.set.imgDateLayout != "" && !a.When.IsZero() {
		out = append(out, a.When.Format(p.set.imgDateLayout))
	}
	if p.set.imgPlace {
		var place []string
		for _, x := range []string{a.Exif.City, a.Exif.State, a.Exif.Country} {
			if x != "" && !(x == a.Exif.Country && p.set.hides(x)) {
				place = append(place, x)
			}
		}
		if len(place) > 0 {
			out = append(out, strings.Join(place, ", "))
		}
	}
	return out
}

// photo draws the next photo, or a pair of portraits, with captions. Photos
// that can't be decoded are skipped; any other error is returned.
func (p *painter) photo(dst *image.RGBA, im *immich) error {
	var err error
	for range 5 {
		if err = p.tryPhoto(dst, im); err == nil {
			return nil
		}
		if _, bad := errors.AsType[badPhoto](err); !bad {
			return err
		}
		log.Printf("skipping a photo: %v", err)
	}
	return err
}

func (p *painter) tryPhoto(dst *image.RGBA, im *immich) error {
	w, h := dst.Rect.Dx(), dst.Rect.Dy()
	first, err := im.next(false)
	if err != nil {
		return err
	}
	show := []asset{first}
	if p.set.split && first.portrait() {
		if second, err := im.next(true); err == nil {
			show = append(show, second)
		}
	}
	for i, a := range show {
		m, err := im.picture(a)
		if err != nil {
			return err
		}
		if err := cover(dst, image.Rect(w*i/len(show), 0, w*(i+1)/len(show), h), m); err != nil {
			return err
		}
	}
	// Darken towards the bottom so the text stays readable.
	for y, top := h*2/3, h*2/3; y < h; y++ {
		k := 256 - 150*(y-top)/(h-top)
		row := dst.Pix[dst.PixOffset(0, y):][:w*4]
		for o := 0; o < len(row); o += 4 {
			for c := range 3 {
				row[o+c] = uint8(int(row[o+c]) * k >> 8)
			}
		}
	}
	for i, a := range show {
		lines := p.caption(a)
		for j, l := range lines {
			text(dst, p.small, l, w*(i+1)/len(show)-h/25, h-h/25-(len(lines)-1-j)*h/27, true)
		}
	}
	return nil
}

// withClock calls show with the clock drawn over canvas, then puts the photo
// back so the next minute can be drawn over it.
func (p *painter) withClock(canvas *image.RGBA, now time.Time, show func(*image.RGBA)) {
	w, h := canvas.Rect.Dx(), canvas.Rect.Dy()
	area := image.Rect(0, h*3/4, w*3/4, h)
	under := image.NewRGBA(area)
	draw.Draw(under, area, canvas, area.Min, draw.Src)
	x, y := h/25, h-h/25
	clip := canvas.SubImage(area).(*image.RGBA)
	if p.set.timeLayout != "" {
		text(clip, p.big, now.Format(p.set.timeLayout), x, y, false)
		y -= h / 8
	}
	if p.set.dateLayout != "" {
		text(clip, p.medium, now.Format(p.set.dateLayout), x, y, false)
	}
	show(canvas)
	draw.Draw(canvas, area, under, area.Min, draw.Src)
}
