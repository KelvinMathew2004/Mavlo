package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/datachannel"
	"github.com/pion/webrtc/v4"
)

const (
	channelLabel = "mavlo-movie-v1"
	maxSignal    = 96 << 10
	blockSize    = 16 << 10
	sendWindow   = 512 << 10
)

var (
	keyPattern    = regexp.MustCompile("^[0-9a-f]{64}$")
	formatPattern = regexp.MustCompile("^[a-z0-9]{1,8}$")
	rangePattern  = regexp.MustCompile(`^bytes=(?:[0-9]{1,19}-[0-9]{0,19}|-[0-9]{1,19})$`)
)

type signal struct {
	Kind   string          `json:"kind"`
	Type   string          `json:"type,omitempty"`
	SDP    string          `json:"sdp,omitempty"`
	Role   string          `json:"role,omitempty"`
	Path   string          `json:"path,omitempty"`
	Key    string          `json:"key,omitempty"`
	Format string          `json:"format,omitempty"`
	Port   int             `json:"port,omitempty"`
	State  json.RawMessage `json:"state,omitempty"`
}

type pipe struct {
	sync.Mutex
	out *json.Encoder
}

func (p *pipe) send(message signal) {
	p.Lock()
	defer p.Unlock()
	_ = p.out.Encode(message)
}

// dtls carries the HTTP-shaped byte-range requests and responses. The helper
// serves one already-open descriptor and offers no filesystem or HTTP proxy.
type movie struct {
	file     *os.File
	size     int64
	modified time.Time
	state    atomic.Value
	slots    chan struct{}
}

func (m *movie) serve(rt *webrtc.DataChannel) {
	select {
	case m.slots <- struct{}{}:
	default:
		_ = rt.Close()
		return
	}
	rt.OnOpen(func() {
		conn, err := rt.DetachWithDeadline()
		if err != nil {
			<-m.slots
			_ = rt.Close()
			return
		}
		go func() {
			defer func() { <-m.slots }()
			defer conn.Close()
			_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
			input := bufio.NewReaderSize(io.LimitReader(conn, 4096), blockSize)
			req, err := http.ReadRequest(input)
			if err != nil || !validRequest(req) {
				return
			}
			// Continue reading while sending so a seek can cancel an old response.
			canceled := make(chan struct{})
			completed := make(chan struct{})
			_ = conn.SetReadDeadline(time.Time{})
			go func() {
				defer close(completed)
				op, err := input.ReadByte()
				if err != nil || op != 1 {
					close(canceled)
				}
			}()
			writer := &response{headers: make(http.Header), stream: newWriter(conn, rt)}
			writer.stream.canceled = canceled
			if req.URL.Path == "/state" {
				body := m.state.Load().(json.RawMessage)
				writer.headers.Set("Content-Length", strconv.Itoa(len(body)))
				writer.headers.Set("Content-Type", "application/json")
				writer.WriteHeader(http.StatusOK)
				if req.Method == http.MethodGet {
					_, _ = writer.Write(body)
				}
			} else {
				writer.headers.Set("Content-Type", "application/octet-stream")
				section := io.NewSectionReader(m.file, 0, m.size)
				http.ServeContent(writer, req, "movie", m.modified, section)
			}
			// Keep the channel alive until the guest has consumed the response.
			select {
			case <-completed:
			case <-time.After(15 * time.Second):
			}
		}()
	})
}

func validRequest(r *http.Request) bool {
	if (r.Method != http.MethodGet && r.Method != http.MethodHead) ||
		r.URL.IsAbs() || r.URL.RawQuery != "" || r.ContentLength != 0 ||
		len(r.TransferEncoding) != 0 || (r.URL.Path != "/movie" && r.URL.Path != "/state") {
		return false
	}
	return validRange(r.Header.Values("Range"))
}

func validRange(values []string) bool {
	return len(values) == 0 || len(values) == 1 && rangePattern.MatchString(values[0])
}

type channelWriter struct {
	conn      datachannel.ReadWriteCloserDeadliner
	rt        *webrtc.DataChannel
	available chan struct{}
	canceled  <-chan struct{}
}

func newWriter(conn datachannel.ReadWriteCloserDeadliner, rt *webrtc.DataChannel) *channelWriter {
	w := &channelWriter{conn: conn, rt: rt, available: make(chan struct{}, 1)}
	rt.SetBufferedAmountLowThreshold(sendWindow / 2)
	rt.OnBufferedAmountLow(func() {
		select {
		case w.available <- struct{}{}:
		default:
		}
	})
	return w
}

func (w *channelWriter) Write(data []byte) (int, error) {
	written := 0
	for len(data) > 0 {
		select {
		case <-w.canceled:
			return written, context.Canceled
		default:
		}
		if w.rt.BufferedAmount() >= sendWindow {
			select {
			case <-w.available:
				continue
			case <-w.canceled:
				return written, context.Canceled
			case <-time.After(12 * time.Second):
				return written, errors.New("peer stream stalled")
			}
		}
		size := min(len(data), blockSize)
		_ = w.conn.SetWriteDeadline(time.Now().Add(12 * time.Second))
		n, err := w.conn.Write(data[:size])
		if err != nil {
			return written + n, err
		}
		if n != size {
			return written + n, io.ErrShortWrite
		}
		written += n
		data = data[n:]
	}
	return written, nil
}

type response struct {
	headers http.Header
	stream  *channelWriter
	status  int
	err     error
}

func (r *response) Header() http.Header { return r.headers }

func (r *response) WriteHeader(status int) {
	if r.status != 0 {
		return
	}
	r.status = status
	if status >= 400 || r.headers.Get("Content-Length") == "" {
		r.headers.Set("Content-Length", "0")
	}
	r.headers.Set("Cache-Control", "no-store")
	r.headers.Set("Connection", "close")
	if _, r.err = fmt.Fprintf(r.stream, "HTTP/1.1 %d %s\r\n", status, http.StatusText(status)); r.err != nil {
		return
	}
	if r.err = r.headers.Write(r.stream); r.err != nil {
		return
	}
	_, r.err = io.WriteString(r.stream, "\r\n")
}

func (r *response) Write(data []byte) (int, error) {
	if r.status == 0 {
		r.WriteHeader(http.StatusOK)
	}
	if r.err != nil {
		return 0, r.err
	}
	if r.status >= 400 {
		return len(data), nil
	}
	return r.stream.Write(data)
}

func guestHTTP(pc *webrtc.PeerConnection, key, format string) http.Handler {
	slots := make(chan struct{}, 8)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var route string
		switch r.URL.Path {
		case "/" + key + "/movie." + format:
			route = "/movie"
		case "/" + key + "/state":
			route = "/state"
		default:
			http.NotFound(w, r)
			return
		}
		if r.URL.RawQuery != "" || (r.Method != http.MethodGet && r.Method != http.MethodHead) ||
			!validRange(r.Header.Values("Range")) {
			http.Error(w, "Invalid movie request", http.StatusBadRequest)
			return
		}
		select {
		case slots <- struct{}{}:
			defer func() { <-slots }()
		default:
			http.Error(w, "Movie stream is busy", http.StatusServiceUnavailable)
			return
		}
		if err := remoteRequest(pc, w, r, route); err != nil {
			// The status is only available before response headers are sent.
			if !errors.Is(err, errBodyInterrupted) {
				http.Error(w, "Movie host is unavailable", http.StatusBadGateway)
			}
		}
	})
}

var errBodyInterrupted = errors.New("movie response interrupted")

func remoteRequest(pc *webrtc.PeerConnection, w http.ResponseWriter, r *http.Request, route string) error {
	rt, err := pc.CreateDataChannel(channelLabel, nil)
	if err != nil {
		return err
	}
	defer rt.Close()
	opened := make(chan datachannel.ReadWriteCloserDeadliner, 1)
	rt.OnOpen(func() {
		conn, _ := rt.DetachWithDeadline()
		opened <- conn
	})
	var conn datachannel.ReadWriteCloserDeadliner
	select {
	case conn = <-opened:
	case <-r.Context().Done():
		return r.Context().Err()
	case <-time.After(8 * time.Second):
		return errors.New("movie data channel did not open")
	}
	if conn == nil {
		return errors.New("movie data channel failed")
	}
	defer conn.Close()
	req, err := http.NewRequest(r.Method, "http://mavlo-direct"+route, nil)
	if err != nil {
		return err
	}
	if value := r.Header.Get("Range"); value != "" {
		req.Header.Set("Range", value)
	}
	_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
	if err := req.Write(newWriter(conn, rt)); err != nil {
		return err
	}
	var control sync.Once
	signalHost := func(op byte) {
		control.Do(func() {
			_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
			_, _ = conn.Write([]byte{op})
		})
	}
	stopCancel := context.AfterFunc(r.Context(), func() { signalHost(0) })
	defer stopCancel()
	reader := bufio.NewReaderSize(conn, blockSize*2)
	drain := func() {
		// Drain the DTLS receive window before resetting an abandoned seek.
		signalHost(0)
		_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
		_, _ = io.Copy(io.Discard, reader)
	}
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	result, err := http.ReadResponse(reader, req)
	if err != nil {
		drain()
		return err
	}
	if result.StatusCode != 200 && result.StatusCode != 206 && result.StatusCode != 416 {
		drain()
		return errors.New("host rejected movie request")
	}
	for _, field := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"} {
		if value := result.Header.Get(field); value != "" {
			w.Header().Set(field, value)
		}
	}
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(result.StatusCode)
	buf := make([]byte, blockSize)
	for {
		_ = conn.SetReadDeadline(time.Now().Add(12 * time.Second))
		n, err := result.Body.Read(buf)
		if n > 0 {
			controller := http.NewResponseController(w)
			_ = controller.SetWriteDeadline(time.Now().Add(15 * time.Second))
			if _, err := w.Write(buf[:n]); err != nil {
				drain()
				return errBodyInterrupted
			}
		}
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			drain()
			return errBodyInterrupted
		}
	}
	_ = result.Body.Close()
	signalHost(1)
	return nil
}

func openPeer(test bool) (*webrtc.PeerConnection, error) {
	settings := webrtc.SettingEngine{}
	settings.DetachDataChannels()
	settings.SetICETimeouts(5*time.Second, 12*time.Second, 2*time.Second)
	config := webrtc.Configuration{}
	if test {
		settings.SetIncludeLoopbackCandidate(true)
		settings.SetIPFilter(func(ip net.IP) bool { return ip.IsLoopback() })
	} else {
		config.ICEServers = []webrtc.ICEServer{{URLs: []string{"stun:stun.cloudflare.com:3478"}}}
		settings.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4, webrtc.NetworkTypeUDP6})
	}
	return webrtc.NewAPI(webrtc.WithSettingEngine(settings)).NewPeerConnection(config)
}

func acceptDescription(pc *webrtc.PeerConnection, update signal, role string) error {
	expected := "offer"
	if role == "guest" {
		expected = "answer"
	}
	if update.Type != expected || len(update.SDP) == 0 || len(update.SDP) > maxSignal ||
		strings.Contains(update.SDP, " typ relay") {
		return errors.New("invalid direct connection description")
	}
	return pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.NewSDPType(update.Type), SDP: update.SDP})
}

func sendDescription(pc *webrtc.PeerConnection, control *pipe, role string) error {
	gathering := webrtc.GatheringCompletePromise(pc)
	var desc webrtc.SessionDescription
	var err error
	if role == "guest" {
		desc, err = pc.CreateOffer(nil)
	} else {
		desc, err = pc.CreateAnswer(nil)
	}
	if err != nil {
		return err
	}
	if err := pc.SetLocalDescription(desc); err != nil {
		return err
	}
	select {
	case <-gathering:
	case <-time.After(9 * time.Second):
		// Host candidates are still usable if the free discovery service is offline.
	}
	desc = *pc.LocalDescription()
	control.send(signal{Kind: "description", Type: desc.Type.String(), SDP: desc.SDP})
	return nil
}

func run(input io.Reader, output io.Writer, test bool) error {
	control := &pipe{out: json.NewEncoder(output)}
	lines := bufio.NewScanner(input)
	lines.Buffer(make([]byte, 4096), maxSignal*2)
	if !lines.Scan() {
		return lines.Err()
	}
	var initial signal
	if err := json.Unmarshal(lines.Bytes(), &initial); err != nil {
		return err
	}
	if initial.Kind != "start" || (initial.Role != "host" && initial.Role != "guest") {
		return errors.New("missing movie role")
	}
	pc, err := openPeer(test)
	if err != nil {
		return err
	}
	defer pc.Close()
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		switch state {
		case webrtc.PeerConnectionStateConnected:
			control.send(signal{Kind: "connected"})
		case webrtc.PeerConnectionStateFailed:
			control.send(signal{Kind: "failed"})
		}
	})
	var source *movie
	if initial.Role == "host" {
		file, err := os.Open(initial.Path)
		if err != nil {
			return err
		}
		defer file.Close()
		info, err := file.Stat()
		if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || !validState(initial.State) {
			return errors.New("invalid original movie")
		}
		source = &movie{file: file, size: info.Size(), modified: info.ModTime(), slots: make(chan struct{}, 8)}
		source.state.Store(initial.State)
		pc.OnDataChannel(func(rt *webrtc.DataChannel) {
			if rt.Label() == channelLabel {
				source.serve(rt)
			} else {
				rt.OnOpen(func() { _ = rt.Close() })
			}
		})
	} else {
		if !keyPattern.MatchString(initial.Key) || !formatPattern.MatchString(initial.Format) {
			return errors.New("invalid private player path")
		}
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			return err
		}
		server := &http.Server{Handler: guestHTTP(pc, initial.Key, initial.Format), ReadHeaderTimeout: 4 * time.Second,
			IdleTimeout: 5 * time.Second, MaxHeaderBytes: 8192}
		defer server.Close()
		go func() { _ = server.Serve(listener) }()
		if _, err := pc.CreateDataChannel("mavlo-connect-v1", nil); err != nil {
			return err
		}
		control.send(signal{Kind: "listener", Port: listener.Addr().(*net.TCPAddr).Port})
		if err := sendDescription(pc, control, initial.Role); err != nil {
			return err
		}
	}
	receivedDescription := false
	for lines.Scan() {
		var update signal
		if err := json.Unmarshal(lines.Bytes(), &update); err != nil {
			return err
		}
		switch update.Kind {
		case "description":
			if receivedDescription {
				return errors.New("duplicate peer description")
			}
			receivedDescription = true
			if err := acceptDescription(pc, update, initial.Role); err != nil {
				return err
			}
			if initial.Role == "host" {
				if err := sendDescription(pc, control, initial.Role); err != nil {
					return err
				}
			}
		case "state":
			if source != nil && validState(update.State) {
				source.state.Store(update.State)
			}
		case "stop":
			return nil
		}
	}
	return lines.Err()
}

func validState(value json.RawMessage) bool {
	return len(value) > 0 && len(value) <= 4096 && json.Valid(value)
}

func main() {
	test := len(os.Args) == 2 && os.Args[1] == "--loopback-test"
	if err := run(os.Stdin, os.Stdout, test); err != nil {
		// The app presents an error without logging movie paths, peer SDP, or credentials.
		_ = json.NewEncoder(os.Stdout).Encode(signal{Kind: "failed"})
		os.Exit(1)
	}
}
