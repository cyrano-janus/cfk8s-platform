module service-live-probes

// Wie bei db-probe: lokal gebaut, mit binary_buildpack gepusht. Die Toolchain
// bestimmt, was an Standardbibliothek (TLS, x509, net/http) im Programm steckt;
// 1.26.10 aus demselben Grund wie in samples/db-probe/go.mod.
go 1.26.10

// Nur die direkten Abhaengigkeiten. go.sum und die indirekten Eintraege
// entstehen erst durch `go mod tidy` (braucht Netz) - sie werden hier
// absichtlich nicht von Hand geschrieben.
require (
	github.com/jackc/pgx/v5 v5.7.6
	github.com/rabbitmq/amqp091-go v1.10.0
)

require (
	github.com/jackc/pgpassfile v1.0.0 // indirect
	github.com/jackc/pgservicefile v0.0.0-20240606120523-5a60cdf6a761 // indirect
	golang.org/x/crypto v0.37.0 // indirect
	golang.org/x/text v0.24.0 // indirect
)
