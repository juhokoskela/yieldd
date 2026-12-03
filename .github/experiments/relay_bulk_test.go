package main

import (
	"bytes"
	"errors"
	"io"
	"net"
	"testing"
	"time"
)

func TestRelayBulkTransfer(t *testing.T) {
	payload := make([]byte, 16<<20)
	for i := range payload {
		payload[i] = byte(i + i/256)
	}
	origin, err := net.Listen("tcp4", "127.0.0.1:0")
	noErr(t, err)
	defer origin.Close()
	const transfers = 4
	done := make(chan error, 1)
	go func() {
		conn, err := origin.Accept()
		if err == nil {
			defer conn.Close()
			err = conn.SetDeadline(time.Now().Add(time.Minute))
		}
		data := make([]byte, len(payload))
		for i := 0; i < transfers && err == nil; i++ {
			_, err = io.ReadFull(conn, data)
			if err == nil && !bytes.Equal(data, payload) {
				err = errors.New("origin received different bytes")
			}
			if err == nil {
				_, err = io.Copy(conn, bytes.NewReader(data))
			}
		}
		done <- err
	}()
	s, _ := testNetwork(t, func(string, string) (net.Conn, error) {
		return net.Dial("tcp4", origin.Addr().String())
	})
	conn, err := guestDial(t.Context(), s, "192.0.2.1:443")
	noErr(t, err)
	defer conn.Close()
	noErr(t, conn.SetDeadline(time.Now().Add(time.Minute)))
	data := make([]byte, len(payload))
	for i := range transfers {
		start := time.Now()
		_, err = io.Copy(conn, bytes.NewReader(payload))
		noErr(t, err)
		_, err = io.ReadFull(conn, data)
		elapsed := time.Since(start)
		noErr(t, err)
		req(t, bytes.Equal(data, payload), "guest received different bytes")
		t.Logf("BULK_RESULT %d %d %.6f", i+1, 2*len(payload), elapsed.Seconds())
	}
	noErr(t, <-done)
}
