import pytest
from fastapi.testclient import TestClient
from sqlalchemy.exc import OperationalError

from app import db, main


@pytest.fixture(autouse=True)
def clean_db(monkeypatch):
    # 앱 종료(lifespan)가 engine.dispose()를 하면 메모리 DB가 비므로 매 테스트 스키마를 다시 확인
    monkeypatch.setattr(main, "_schema_ready", False)
    main.ensure_schema()
    with main.engine.begin() as conn:
        conn.execute(db.ItemRow.__table__.delete())


@pytest.fixture
def client():
    with TestClient(main.app) as c:  # with: lifespan(시작/종료)까지 실행
        yield c


def test_livez_and_legacy_health(client):
    for path in ("/livez", "/health"):
        res = client.get(path)
        assert res.status_code == 200
        assert res.json() == {"status": "ok"}


def test_readyz_ok(client):
    res = client.get("/readyz")
    assert res.status_code == 200
    assert res.json() == {"status": "ok"}


def test_readyz_returns_503_when_db_down(client, monkeypatch):
    def broken_connect():
        raise OperationalError("SELECT 1", {}, Exception("connection refused"))

    monkeypatch.setattr(main.engine, "connect", broken_connect)
    res = client.get("/readyz")
    assert res.status_code == 503
    assert res.json() == {"status": "unavailable"}


def test_startup_survives_db_down(monkeypatch):
    """DB가 아직 없어도 프로세스는 떠야 함 (readyz가 나중에 재시도)."""

    def broken_init(_engine):
        raise OperationalError("CREATE TABLE", {}, Exception("connection refused"))

    monkeypatch.setattr(main, "_schema_ready", False)
    monkeypatch.setattr(main, "init_schema", broken_init)
    with TestClient(main.app) as c:
        assert c.get("/livez").status_code == 200
        assert c.get("/readyz").status_code == 503


def test_version_defaults_to_dev(client):
    res = client.get("/version")
    assert res.status_code == 200
    assert res.json() == {"version": "dev"}


def test_list_items(client):
    assert client.get("/items").json() == {}

    client.post("/items/2", json={"name": "book", "price": 12})
    client.post("/items/1", json={"name": "pen", "price": 1.5})
    res = client.get("/items")
    assert res.status_code == 200
    assert res.json() == {"1": {"name": "pen", "price": 1.5}, "2": {"name": "book", "price": 12.0}}


def test_create_and_get_item(client):
    res = client.post("/items/1", json={"name": "pen", "price": 1.5})
    assert res.status_code == 201

    res = client.get("/items/1")
    assert res.status_code == 200
    assert res.json() == {"name": "pen", "price": 1.5}


def test_duplicate_item_returns_409(client):
    client.post("/items/1", json={"name": "pen", "price": 1.5})
    res = client.post("/items/1", json={"name": "pen", "price": 1.5})
    assert res.status_code == 409


def test_missing_item_returns_404(client):
    assert client.get("/items/999").status_code == 404


def test_delete_item(client):
    client.post("/items/1", json={"name": "pen", "price": 1.5})
    assert client.delete("/items/1").status_code == 204
    assert client.get("/items/1").status_code == 404
    assert client.delete("/items/1").status_code == 404


@pytest.mark.parametrize(
    "body",
    [{"name": "", "price": 1}, {"name": "pen", "price": -1}, {"name": "pen"}],
)
def test_invalid_item_returns_422(client, body):
    assert client.post("/items/1", json=body).status_code == 422


@pytest.mark.parametrize(
    ("given", "expected"),
    [
        ("postgresql://app:pw@db-rw:5432/app", "postgresql+psycopg://app:pw@db-rw:5432/app"),
        ("sqlite://", "sqlite://"),
    ],
)
def test_database_url_uses_psycopg_driver(monkeypatch, given, expected):
    monkeypatch.setenv("DATABASE_URL", given)
    assert db.database_url() == expected


def test_make_engine_file_sqlite(tmp_path):
    engine = db.make_engine(f"sqlite:///{tmp_path}/t.db")
    db.init_schema(engine)
    db.init_schema(engine)  # 두 번 불러도 안전
    engine.dispose()
