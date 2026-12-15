# Exercise 4 - Solution

The completed project is in [`skeleton/`](skeleton). The original `Exc_4/skeleton` is unchanged.

## Why a solution folder?

The README in the repository root says: "Put the completed exercise in a `solution/` folder,
i.e. `Exc_2/solution`". The project was therefore copied, using the same layout as `Exc_3/solution`:

```bash
cd Exc_4
mkdir solution
cp -R skeleton solution/skeleton
cd solution/skeleton
```

All commands below are run from `Exc_4/solution/skeleton`.

## Quick start

```bash
./run.sh
```

Then open http://localhost:3000. If port 3000 is already in use, choose another one:

```bash
APP_PORT=3001 ./run.sh
```

## Changed files

| File | Change |
|------|--------|
| `repository/db.go` | `prepopulate` creates drinks and orders |
| `Dockerfile` | Multi-stage build |
| `run.sh` | Builds the image, starts the database and the orderservice |

## 1. Start PostgreSQL

Create a network first, so that the orderservice can reach the database by its container name:

```bash
docker network create exc4-net
```

Start the database:

```bash
docker run -d \
  --name exc4-db \
  --network exc4-net \
  --env-file debug.env \
  -p 127.0.0.1:5555:5555 \
  -v exc4-db-data:/var/lib/postgresql/18/docker \
  postgres:18
```

| Option | Meaning |
|--------|---------|
| `-d` | Run in the background |
| `--env-file debug.env` | Sets database name, user, password and port |
| `-p 127.0.0.1:5555:5555` | Makes the database reachable from this computer only |
| `-v exc4-db-data:...` | Stores the data in a named volume, so it survives removing the container |

**Port:** the exercise README lists `PGPORT=5432`, but the provided `debug.env` contains `PGPORT=5555`.
PostgreSQL reads `PGPORT` too, so it listens on 5555 *inside* the container, and `-p 5432:5432` would not work.

Check that the database is ready and that the data directory is the mounted one:

```bash
docker exec exc4-db pg_isready -h 127.0.0.1 -U docker -d order
docker exec exc4-db psql -U docker -d order -c 'SHOW data_directory'
```

### Connect a database viewer

| Setting | Value |
|---------|-------|
| Host | `127.0.0.1` |
| Port | `5555` |
| Database | `order` |
| User / password | `docker` / `docker` |

The tables `drinks` and `orders` appear after the orderservice has started for the first time.

## 2. Prepopulate the database

`NewDatabaseHandler` already connects, creates the tables (`AutoMigrate`) and calls `prepopulate`.
The two todos in `repository/db.go` were replaced with:

```go
// use a transaction, so a failure never leaves drinks without orders
return dbConn.Transaction(func(tx *gorm.DB) error {
	// create drink menu
	drinks := []model.Drink{
		{Name: "Beer", Price: 4.50, Description: "Cold lager, 0.5l"},
		{Name: "Spritzer", Price: 3.80, Description: "White wine with soda"},
		{Name: "Coffee", Price: 2.90, Description: "Hot and strong"},
	}
	// passing a pointer lets GORM write the generated IDs back into the slice
	if err := tx.Create(&drinks).Error; err != nil {
		return err
	}
	// create orders, these reference the drinks created above
	orders := []model.Order{
		{Amount: 2, DrinkID: drinks[0].ID},
		{Amount: 1, DrinkID: drinks[1].ID},
		{Amount: 3, DrinkID: drinks[0].ID},
		{Amount: 4, DrinkID: drinks[2].ID},
	}
	return tx.Create(&orders).Error
})
```

- Drinks are created first, because `drink_id` in `orders` is a foreign key.
- The existing check at the start of `prepopulate` skips this step if drinks already exist.
  Without the transaction, a failure after creating the drinks would mean the orders are never created.

## 3. Multi-stage Dockerfile

```dockerfile
# Stage 1: compile the application
FROM golang:1.27 AS builder
WORKDIR /app
COPY . /app
RUN sh scripts/build-application.sh

# Stage 2: only contains the compiled binary
FROM alpine AS run
WORKDIR /app
COPY --from=builder /app/ordersystem /app/ordersystem
EXPOSE 3000
CMD ["/app/ordersystem"]
```

- The script is started with `sh`, because it is not marked as executable.
- The script builds with `CGO_ENABLED=0`. The binary is therefore static and runs on `alpine`,
  which does not include the C library used by the `golang` image.
- The frontend is embedded in the binary, so only one file has to be copied.
- The final image is about 42 MB, as it does not contain the Go toolchain or the source code.

## 4. Build and run the orderservice

```bash
docker build -t orderservice .
```

```bash
docker run -d \
  --name exc4-orderservice \
  --network exc4-net \
  --env-file debug.env \
  -e DB_HOST=exc4-db \
  -p 127.0.0.1:3000:3000 \
  orderservice
```

`debug.env` sets `DB_HOST=127.0.0.1`, but inside a container this is the container itself.
`-e DB_HOST=exc4-db` overrides it with the name of the database container.

**Why not `--network host`?** The README suggests it as a tip. On macOS it only works after enabling host
networking in Docker Desktop. A Docker network works without changing any settings.

## 5. Script

`run.sh` contains all the commands above. In addition, it

- removes the containers of a previous run, but keeps the data,
- waits until the database accepts connections, because the orderservice exits if it cannot connect,
- reads the database port from `debug.env`.

## 6. Test

```bash
curl localhost:3000/api/menu
curl localhost:3000/api/order/all
curl localhost:3000/api/order/totalled
curl -X POST localhost:3000/api/order \
  -H 'Content-Type: application/json' \
  -d '{"drink_id": 2, "amount": 10}'
```

| Check | Result |
|-------|--------|
| `/api/menu` | 3 drinks |
| `/api/order/totalled` on a new database | drink 1: 5, drink 2: 1, drink 3: 4 |
| `/` and `/openapi/index.html` | HTTP 200 |
| Post an order for 10 of drink 2, then run `run.sh` again | Drink 2 total is 11, so the data is persistent |
| Number of drinks after the second run | Still 3, so nothing is created twice |

## Useful commands

```bash
docker logs exc4-orderservice                  # show logs
docker exec -it exc4-db psql -U docker -d order   # open a SQL shell
docker rm -f -v exc4-orderservice exc4-db      # remove the containers, keep the data
docker network rm exc4-net                     # remove the network
```

Start again with an empty database (**permanently deletes all data in it**), after removing the containers:

```bash
docker volume rm exc4-db-data
```
