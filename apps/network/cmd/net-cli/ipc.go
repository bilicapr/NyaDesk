package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"time"

	"nyadesk/net/internal/ipc"
)

type ipcClient struct {
	net.Conn
	ctx      context.Context
	sequence int
	pending  []envelope
}

type envelope struct {
	ID     string          `json:"id"`
	OK     bool            `json:"ok"`
	Result json.RawMessage `json:"result"`
	Error  *ipc.Fault      `json:"error"`
	Event  string          `json:"event"`
	Data   json.RawMessage `json:"data"`
	kind   byte
	raw    []byte
}

func openIPC(ctx context.Context, profile, role string, media bool) (*ipcClient, error) {
	conn, err := ipc.Dial(ctx, profile, media)
	if err != nil {
		return nil, err
	}
	c := &ipcClient{Conn: conn, ctx: ctx}
	method := "hello"
	params := map[string]any{"role": role}
	if media {
		method = "media.hello"
	} else {
		params["profile"], params["proto"] = profile, 1
	}
	if err := c.rpc(method, params, nil); err != nil {
		c.Close()
		return nil, err
	}
	return c, nil
}

func (c *ipcClient) deadline() time.Time {
	d := time.Now().Add(5 * time.Second)
	if deadline, ok := c.ctx.Deadline(); ok && deadline.Before(d) {
		return deadline
	}
	return d
}

func (c *ipcClient) write(kind byte, data []byte) error {
	if err := c.SetWriteDeadline(c.deadline()); err != nil {
		return err
	}
	return ipc.WriteFrame(c, kind, data)
}

func (c *ipcClient) read() (envelope, error) {
	if err := c.SetReadDeadline(c.deadline()); err != nil {
		return envelope{}, err
	}
	kind, data, err := ipc.ReadFrame(c)
	if err != nil {
		return envelope{}, err
	}
	e := envelope{kind: kind, raw: data}
	if kind == ipc.Control {
		err = json.Unmarshal(data, &e)
	}
	return e, err
}

func (c *ipcClient) rpc(method string, params any, out any) error {
	c.sequence++
	id := fmt.Sprint(c.sequence)
	p, err := json.Marshal(params)
	if err != nil {
		return err
	}
	b, err := json.Marshal(ipc.Request{ID: id, Method: method, Params: p})
	if err != nil {
		return err
	}
	if err := c.write(ipc.Control, b); err != nil {
		return err
	}
	for {
		e, err := c.read()
		if err != nil {
			return fmt.Errorf("%s: %w", method, err)
		}
		if e.ID == id {
			if !e.OK {
				if e.Error != nil {
					return e.Error
				}
				return errors.New(method + " rejected")
			}
			if out != nil {
				return json.Unmarshal(e.Result, out)
			}
			return nil
		}
		if len(c.pending) >= 64 {
			return errors.New("too many queued IPC events")
		}
		c.pending = append(c.pending, e)
	}
}

func (c *ipcClient) match(f func(envelope) (bool, error)) (envelope, error) {
	for i, e := range c.pending {
		ok, err := f(e)
		if err != nil {
			return envelope{}, err
		}
		if ok {
			c.pending = append(c.pending[:i], c.pending[i+1:]...)
			return e, nil
		}
	}
	for {
		e, err := c.read()
		if err != nil {
			return envelope{}, err
		}
		ok, err := f(e)
		if err != nil || ok {
			return e, err
		}
		if len(c.pending) >= 64 {
			return envelope{}, errors.New("too many queued IPC events")
		}
		c.pending = append(c.pending, e)
	}
}

func (c *ipcClient) state(id, state string) error {
	_, err := c.match(func(e envelope) (bool, error) {
		if e.Event == "error" {
			var fault ipc.Fault
			if json.Unmarshal(e.Data, &fault) == nil {
				return false, &fault
			}
		}
		if e.Event != "session.state" {
			return false, nil
		}
		var msg struct {
			ID    string     `json:"session_id"`
			State string     `json:"state"`
			Error *ipc.Fault `json:"error"`
		}
		if err := json.Unmarshal(e.Data, &msg); err != nil {
			return false, err
		}
		if msg.ID != id {
			return false, nil
		}
		if msg.Error != nil {
			return false, msg.Error
		}
		return msg.State == state, nil
	})
	if err != nil {
		return fmt.Errorf("waiting for state %s: %w", state, err)
	}
	return nil
}
