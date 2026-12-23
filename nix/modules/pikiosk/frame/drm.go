package main

// Minimal KMS output: one dumb buffer, one SETCRTC. After that the display
// controller scans the buffer out by itself, so a still picture costs no CPU.

import (
	"errors"
	"fmt"
	"image"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"unsafe"
)

type modeInfo struct {
	Clock                                         uint32
	Hdisplay, HsyncStart, HsyncEnd, Htotal, Hskew uint16
	Vdisplay, VsyncStart, VsyncEnd, Vtotal, Vscan uint16
	Vrefresh, Flags, Type                         uint32
	Name                                          [32]byte
}
type cardRes struct {
	Fbs, Crtcs, Conns, Encs     uint64
	NFbs, NCrtcs, NConns, NEncs uint32
	MinW, MaxW, MinH, MaxH      uint32
}
type getConn struct {
	Encs, Modes, Props, PropVals                         uint64
	NModes, NProps, NEncs, Enc, ID, Type, TypeID, Status uint32
	MmW, MmH, Subpixel, Pad                              uint32
}
type getEnc struct{ ID, Type, Crtc, PossibleCrtcs, PossibleClones uint32 }
type setCrtc struct {
	Conns                                  uint64
	NConns, ID, Fb, X, Y, Gamma, ModeValid uint32
	Mode                                   modeInfo
}
type fbCmd struct{ Fb, W, H, Pitch, Bpp, Depth, Handle uint32 }
type createDumb struct {
	H, W, Bpp, Flags, Handle, Pitch uint32
	Size                            uint64
}
type mapDumb struct {
	Handle, Pad uint32
	Offset      uint64
}

type screen struct {
	f     *os.File
	w, h  int
	pitch int
	mem   []byte
}

func ioctl(f *os.File, nr, size uintptr, p unsafe.Pointer) error {
	req := uintptr(3)<<30 | size<<16 | uintptr('d')<<8 | nr
	for {
		_, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), req, uintptr(p))
		if e == syscall.EINTR || e == syscall.EAGAIN {
			continue
		}
		if e != 0 {
			return fmt.Errorf("drm ioctl %#x: %w", nr, e)
		}
		return nil
	}
}
func ptr(s []uint32) uint64 {
	if len(s) == 0 {
		return 0
	}
	return uint64(uintptr(unsafe.Pointer(&s[0])))
}

// openScreen takes over the first connected display, in its preferred mode.
func openScreen() (*screen, error) {
	cards, _ := filepath.Glob("/dev/dri/card*")
	err := errors.New("no /dev/dri/card* device")
	for _, c := range cards {
		var f *os.File
		if f, err = os.OpenFile(c, os.O_RDWR, 0); err != nil {
			continue
		}
		var s *screen
		if s, err = takeOver(f); err == nil {
			return s, nil
		}
		err = fmt.Errorf("%s: %w", c, err)
		f.Close()
	}
	return nil, err
}

func takeOver(f *os.File) (*screen, error) {
	r := new(cardRes)
	if err := ioctl(f, 0xA0, unsafe.Sizeof(*r), unsafe.Pointer(r)); err != nil {
		return nil, err
	}
	crtcs, conns := make([]uint32, r.NCrtcs), make([]uint32, r.NConns)
	r2 := &cardRes{Crtcs: ptr(crtcs), Conns: ptr(conns), NCrtcs: r.NCrtcs, NConns: r.NConns}
	if err := ioctl(f, 0xA0, unsafe.Sizeof(*r2), unsafe.Pointer(r2)); err != nil {
		return nil, err
	}
	for _, id := range conns {
		c := &getConn{ID: id}
		if ioctl(f, 0xA7, unsafe.Sizeof(*c), unsafe.Pointer(c)) != nil || c.Status != 1 || c.NModes == 0 {
			continue
		}
		modes, encs := make([]modeInfo, c.NModes), make([]uint32, c.NEncs)
		c2 := &getConn{ID: id, NModes: c.NModes, NEncs: c.NEncs, Modes: uint64(uintptr(unsafe.Pointer(&modes[0]))), Encs: ptr(encs)}
		if err := ioctl(f, 0xA7, unsafe.Sizeof(*c2), unsafe.Pointer(c2)); err != nil {
			return nil, err
		}
		mode := modes[0]
		for _, m := range modes {
			if m.Type&8 != 0 { // preferred
				mode = m
				break
			}
		}
		crtc := uint32(0)
		for _, e := range encs {
			g := &getEnc{ID: e}
			if ioctl(f, 0xA6, unsafe.Sizeof(*g), unsafe.Pointer(g)) != nil {
				continue
			}
			for i, cr := range crtcs {
				if crtc == 0 && g.PossibleCrtcs&(1<<i) != 0 {
					crtc = cr
				}
			}
			if g.Crtc != 0 {
				crtc = g.Crtc
			}
		}
		if crtc == 0 {
			continue
		}
		w, h := uint32(mode.Hdisplay), uint32(mode.Vdisplay)
		d := &createDumb{H: h, W: w, Bpp: 32}
		if err := ioctl(f, 0xB2, unsafe.Sizeof(*d), unsafe.Pointer(d)); err != nil {
			return nil, err
		}
		fb := &fbCmd{W: w, H: h, Pitch: d.Pitch, Bpp: 32, Depth: 24, Handle: d.Handle}
		if err := ioctl(f, 0xAE, unsafe.Sizeof(*fb), unsafe.Pointer(fb)); err != nil {
			return nil, err
		}
		m := &mapDumb{Handle: d.Handle}
		if err := ioctl(f, 0xB3, unsafe.Sizeof(*m), unsafe.Pointer(m)); err != nil {
			return nil, err
		}
		mem, err := syscall.Mmap(int(f.Fd()), int64(m.Offset), int(d.Size), syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
		if err != nil {
			return nil, err
		}
		cs := []uint32{id}
		s := &setCrtc{Conns: ptr(cs), NConns: 1, ID: crtc, Fb: fb.Fb, ModeValid: 1, Mode: mode}
		if err := ioctl(f, 0xA2, unsafe.Sizeof(*s), unsafe.Pointer(s)); err != nil {
			return nil, err
		}
		runtime.KeepAlive(cs)
		runtime.KeepAlive(modes)
		runtime.KeepAlive(encs)
		return &screen{f: f, w: int(w), h: int(h), pitch: int(d.Pitch), mem: mem}, nil
	}
	return nil, errors.New("no connected display")
}

// show copies the canvas into the XRGB8888 scanout buffer.
func (s *screen) show(c *image.RGBA) {
	for y := range s.h {
		src, dst := c.Pix[y*c.Stride:][:s.w*4], s.mem[y*s.pitch:][:s.w*4]
		for x := 0; x < len(src); x += 4 {
			dst[x], dst[x+1], dst[x+2], dst[x+3] = src[x+2], src[x+1], src[x], 255
		}
	}
}
