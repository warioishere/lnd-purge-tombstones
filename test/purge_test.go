//go:build kvdb_postgres

package channeldb

import (
	"context"
	"encoding/json"
	"os"
	"sort"
	"testing"
	"time"

	"github.com/lightningnetwork/lnd/kvdb"
	"github.com/lightningnetwork/lnd/kvdb/postgres"
	"github.com/lightningnetwork/lnd/kvdb/sqlbase"
	"github.com/lightningnetwork/lnd/lnwire"
	"github.com/stretchr/testify/require"
)

type snap struct{ Open, Closed, Pending, Hist []string }

func openPG(t *testing.T) *ChannelStateDB {
	sqlbase.Init(0)
	b, err := kvdb.Open(kvdb.PostgresBackendName, context.Background(),
		&postgres.Config{Dsn: os.Getenv("PG_DSN"), Timeout: time.Minute,
			MaxConnections: 10}, "channeldb")
	require.NoError(t, err)
	db, err := CreateWithBackend(b, OptionTombstoneClosedChannels(true),
		OptionPruneRevocationLog(os.Getenv("PRUNE") != ""))
	require.NoError(t, err)
	t.Cleanup(func() { db.Close() })
	return db.ChannelStateDB()
}

func take(t *testing.T, c *ChannelStateDB) snap {
	var s snap
	open, err := c.FetchAllChannels()
	require.NoError(t, err)
	for _, ch := range open {
		s.Open = append(s.Open, ch.FundingOutpoint.String())
		got, err := fetchByID(c,
			lnwire.NewChanIDFromOutPoint(ch.FundingOutpoint))
		require.NoError(t, err)
		require.Equal(t, ch.FundingOutpoint, got.FundingOutpoint)
		require.Equal(t, 5, countRevlog(t, c, ch))
	}
	closed, err := c.FetchClosedChannels(false)
	require.NoError(t, err)
	for _, ch := range closed {
		s.Closed = append(s.Closed, ch.ChanPoint.String())
		_, err := c.FetchChannel(ch.ChanPoint)
		require.ErrorIs(t, err, ErrChannelNotFound)
		h, err := c.FetchHistoricalChannel(&ch.ChanPoint)
		require.NoError(t, err)
		s.Hist = append(s.Hist, h.FundingOutpoint.String())
	}
	pend, err := c.FetchClosedChannels(true)
	require.NoError(t, err)
	for _, ch := range pend {
		s.Pending = append(s.Pending, ch.ChanPoint.String())
	}
	sort.Strings(s.Open)
	sort.Strings(s.Closed)
	sort.Strings(s.Pending)
	sort.Strings(s.Hist)
	return s
}

func TestPurgeSetup(t *testing.T) {
	c := openPG(t)
	for i := 0; i < 12; i++ {
		ch := createTestChannel(t, c, openChannelOption())
		writeRevlog(t, c, ch, 5)
		writePackages(t, c, ch)
		if i < 4 {
			continue
		}
		require.NoError(t, c.CloseChannel(ch, &ChannelCloseSummary{
			ChanPoint: ch.FundingOutpoint, RemotePub: ch.IdentityPub,
			ChainHash: ch.ChainHash, ShortChanID: ch.ShortChannelID,
			CloseType: CooperativeClose, IsPending: i >= 10,
		}))
	}
	s := take(t, c)
	require.Len(t, s.Open, 4)
	require.Len(t, s.Closed, 8)
	require.Len(t, s.Pending, 2)
	raw, _ := json.Marshal(s)
	require.NoError(t, os.WriteFile(os.Getenv("SNAP"), raw, 0600))
}

func TestPurgeVerify(t *testing.T) {
	c := openPG(t)
	raw, err := os.ReadFile(os.Getenv("SNAP"))
	require.NoError(t, err)
	var want snap
	require.NoError(t, json.Unmarshal(raw, &want))
	require.Equal(t, want, take(t, c))

	if os.Getenv("FINAL") == "" {
		return
	}
	// The database must still take new channels and closes.
	uniqueOutputIndex.Store(100)
	ch := createTestChannel(t, c, openChannelOption())
	closeChannelForTest(t, c, ch)
}
