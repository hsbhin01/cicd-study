"""DB 연결과 테이블 정의.

- 운영(k8s): CloudNativePG가 만든 Secret의 uri를 DATABASE_URL로 받음 (postgresql://...)
- DATABASE_URL이 없으면 메모리 SQLite (파드마다 따로, 재시작하면 사라짐 = 이전 버전과 같은 동작).
  매니페스트에 DATABASE_URL이 들어가기 전에 이 이미지를 먼저 배포해도 깨지지 않게 하기 위함
"""

import logging
import os

from sqlalchemy import Engine, String, create_engine, text
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column
from sqlalchemy.pool import StaticPool

log = logging.getLogger(__name__)

# 여러 파드가 동시에 시작해도 테이블 생성은 한 번에 하나만 (PostgreSQL advisory lock 번호)
_SCHEMA_LOCK_ID = 727274


class Base(DeclarativeBase):
    pass


class ItemRow(Base):
    __tablename__ = "items"

    id: Mapped[int] = mapped_column(primary_key=True, autoincrement=False)
    name: Mapped[str] = mapped_column(String(200))
    price: Mapped[float]


def database_url() -> str:
    url = os.getenv("DATABASE_URL", "sqlite://")
    # CloudNativePG의 uri는 드라이버 없이 postgresql:// → psycopg(v3) 드라이버를 지정
    if url.startswith("postgresql://"):
        url = "postgresql+psycopg://" + url.removeprefix("postgresql://")
    return url


def make_engine(url: str) -> Engine:
    if url.startswith("sqlite"):
        # 메모리 SQLite는 연결마다 DB가 따로 생기므로 연결 하나를 공유 (테스트용)
        pool = {"poolclass": StaticPool} if url in ("sqlite://", "sqlite:///:memory:") else {}
        return create_engine(url, connect_args={"check_same_thread": False}, **pool)
    return create_engine(
        url,
        pool_pre_ping=True,  # 끊긴 연결(DB 재시작, failover)을 쓰기 전에 걸러냄
        pool_size=5,
        connect_args={"connect_timeout": 3},  # DB가 없을 때 readyz가 오래 매달리지 않게
    )


def init_schema(engine: Engine) -> None:
    """테이블이 없으면 만듦 (여러 번 호출해도 안전)."""
    with engine.begin() as conn:
        if conn.dialect.name == "postgresql":  # pragma: no cover - e2e(실제 PostgreSQL)에서 검증
            conn.execute(text("SELECT pg_advisory_xact_lock(:id)"), {"id": _SCHEMA_LOCK_ID})
        Base.metadata.create_all(conn)
    log.info("schema ready")
