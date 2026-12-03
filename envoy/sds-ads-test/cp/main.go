// Minimal ADS server: serves one STATIC cluster whose upstream TLS context gets its
// client cert and CA from SDS secrets delivered over ADS. The secrets carry only
// filenames, so Envoy is expected to watch the files and reload on rotation.
package main

import (
	"context"
	"flag"
	"log"
	"net"
	"time"

	clusterv3 "github.com/envoyproxy/go-control-plane/envoy/config/cluster/v3"
	corev3 "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	endpointv3 "github.com/envoyproxy/go-control-plane/envoy/config/endpoint/v3"
	discoveryv3 "github.com/envoyproxy/go-control-plane/envoy/service/discovery/v3"
	secretv3 "github.com/envoyproxy/go-control-plane/envoy/service/secret/v3"
	tlsv3 "github.com/envoyproxy/go-control-plane/envoy/extensions/transport_sockets/tls/v3"
	"github.com/envoyproxy/go-control-plane/pkg/cache/types"
	"github.com/envoyproxy/go-control-plane/pkg/cache/v3"
	resourcev3 "github.com/envoyproxy/go-control-plane/pkg/resource/v3"
	serverv3 "github.com/envoyproxy/go-control-plane/pkg/server/v3"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/types/known/anypb"
	"google.golang.org/protobuf/types/known/durationpb"
)

func adsSource() *corev3.ConfigSource {
	return &corev3.ConfigSource{
		ResourceApiVersion:    corev3.ApiVersion_V3,
		ConfigSourceSpecifier: &corev3.ConfigSource_Ads{Ads: &corev3.AggregatedConfigSource{}},
	}
}

func file(p string) *corev3.DataSource {
	return &corev3.DataSource{Specifier: &corev3.DataSource_Filename{Filename: p}}
}

func main() {
	addr := flag.String("addr", "127.0.0.1:18901", "listen address")
	dir := flag.String("dir", "", "directory holding tls.crt, tls.key, ca.crt (k8s-style symlinks)")
	flag.Parse()

	upstream := &tlsv3.UpstreamTlsContext{
		Sni: "sds.example.com",
		CommonTlsContext: &tlsv3.CommonTlsContext{
			TlsCertificateSdsSecretConfigs: []*tlsv3.SdsSecretConfig{{Name: "ads/cert", SdsConfig: adsSource()}},
			ValidationContextType: &tlsv3.CommonTlsContext_ValidationContextSdsSecretConfig{
				ValidationContextSdsSecretConfig: &tlsv3.SdsSecretConfig{Name: "ads/ca", SdsConfig: adsSource()},
			},
		},
	}
	upstreamAny, err := anypb.New(upstream)
	if err != nil {
		log.Fatal(err)
	}

	cluster := &clusterv3.Cluster{
		Name:                 "ads",
		ClusterDiscoveryType: &clusterv3.Cluster_Type{Type: clusterv3.Cluster_STATIC},
		ConnectTimeout:       durationpb.New(time.Second),
		LoadAssignment: &endpointv3.ClusterLoadAssignment{
			ClusterName: "ads",
			Endpoints: []*endpointv3.LocalityLbEndpoints{{LbEndpoints: []*endpointv3.LbEndpoint{{
				HostIdentifier: &endpointv3.LbEndpoint_Endpoint{Endpoint: &endpointv3.Endpoint{
					Address: &corev3.Address{Address: &corev3.Address_SocketAddress{SocketAddress: &corev3.SocketAddress{
						Address: "127.0.0.1", PortSpecifier: &corev3.SocketAddress_PortValue{PortValue: 1},
					}}},
				}},
			}}}},
		},
		TransportSocket: &corev3.TransportSocket{
			Name:       "envoy.transport_sockets.tls",
			ConfigType: &corev3.TransportSocket_TypedConfig{TypedConfig: upstreamAny},
		},
	}

	certSecret := &tlsv3.Secret{
		Name: "ads/cert",
		Type: &tlsv3.Secret_TlsCertificate{TlsCertificate: &tlsv3.TlsCertificate{
			CertificateChain: file(*dir + "/tls.crt"),
			PrivateKey:       file(*dir + "/tls.key"),
		}},
	}
	caSecret := &tlsv3.Secret{
		Name: "ads/ca",
		Type: &tlsv3.Secret_ValidationContext{ValidationContext: &tlsv3.CertificateValidationContext{
			TrustedCa: file(*dir + "/ca.crt"),
		}},
	}

	snapCache := cache.NewSnapshotCache(true, cache.IDHash{}, nil)
	snap, err := cache.NewSnapshot("1", map[resourcev3.Type][]types.Resource{
		resourcev3.ClusterType: {cluster},
		resourcev3.SecretType:  {certSecret, caSecret},
	})
	if err != nil {
		log.Fatal(err)
	}
	if err := snapCache.SetSnapshot(context.Background(), "test", snap); err != nil {
		log.Fatal(err)
	}

	srv := serverv3.NewServer(context.Background(), snapCache, nil)
	g := grpc.NewServer()
	discoveryv3.RegisterAggregatedDiscoveryServiceServer(g, srv)
	secretv3.RegisterSecretDiscoveryServiceServer(g, srv)
	lis, err := net.Listen("tcp", *addr)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("ADS listening on %s (snapshot version 1, never updated)", *addr)
	log.Fatal(g.Serve(lis))
}
