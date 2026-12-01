package usage

import "testing"

func TestParse(t *testing.T) {
	raw := []byte(`{"node":{"nodeName":"n1"},"pods":[
	  {"podRef":{"name":"pg-1","namespace":"drill"},"volume":[
	    {"name":"pgdata","capacityBytes":4000,"usedBytes":3000,"availableBytes":800,"pvcRef":{"name":"pg-1","namespace":"drill"}},
	    {"name":"scratch","capacityBytes":100,"usedBytes":1}
	  ]},
	  {"podRef":{"name":"other","namespace":"x"},"volume":[
	    {"name":"d","capacityBytes":10,"usedBytes":5,"pvcRef":{"name":"data","namespace":"x"}}
	  ]}
	]}`)
	got, err := Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 {
		t.Fatalf("got %d PVCs, want 2 (volumes without a pvcRef are skipped)", len(got))
	}
	// Reserved blocks: capacity is what the database can use, used + available.
	if s := got[Key{"drill", "pg-1"}]; s.Capacity != 3800 || s.Used != 3000 || s.Available != 800 {
		t.Fatalf("pg-1 = %+v", s)
	}
	if s := got[Key{"x", "data"}]; s.Capacity != 10 || s.Used != 5 {
		t.Fatalf("data = %+v", s)
	}
}

func TestParseBad(t *testing.T) {
	if _, err := Parse([]byte("{")); err == nil {
		t.Fatal("want an error")
	}
}
