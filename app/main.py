import logging
import os
from collections.abc import Iterator
from contextlib import asynccontextmanager
from typing import Annotated

from fastapi import Depends, FastAPI, HTTPException
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field
from sqlalchemy import select, text
from sqlalchemy.exc import IntegrityError, SQLAlchemyError
from sqlalchemy.orm import Session

from app.db import ItemRow, database_url, init_schema, make_engine

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("app")

# 이미지를 빌드할 때 CD가 넣어 주는 값 (예: sha-0771562). 로컬/테스트에서는 "dev".
APP_VERSION = os.getenv("APP_VERSION", "dev")

engine = make_engine(database_url())
_schema_ready = False


def ensure_schema() -> None:
    """DB가 늦게 뜨는 경우를 위해, 성공할 때까지 시작 시점과 readyz에서 시도."""
    global _schema_ready
    if not _schema_ready:
        init_schema(engine)
        _schema_ready = True


@asynccontextmanager
async def lifespan(_: FastAPI):
    try:
        ensure_schema()
    except SQLAlchemyError as e:  # DB가 아직 없어도 프로세스는 띄움 → readyz가 계속 재시도
        log.warning("database not ready at startup: %s", e.__class__.__name__)
    yield
    engine.dispose()


app = FastAPI(title="cicd-study", lifespan=lifespan)


def get_session() -> Iterator[Session]:
    with Session(engine) as session:
        yield session


SessionDep = Annotated[Session, Depends(get_session)]


class Item(BaseModel):
    name: str = Field(min_length=1, max_length=200)
    price: float = Field(ge=0)


@app.get("/livez")
@app.get("/health")  # 이전 버전 호환
def livez() -> dict[str, str]:
    """프로세스가 살아 있는가 (DB와 무관). 실패하면 kubelet이 컨테이너를 재시작."""
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    """요청을 받을 준비가 됐는가 (DB 연결 + 테이블). 실패하면 Service에서 빠짐 (재시작은 안 함)."""
    try:
        ensure_schema()
        with engine.connect() as conn:
            conn.execute(text("SELECT 1"))
    except SQLAlchemyError as e:
        log.warning("readiness failed: %s", e.__class__.__name__)
        return JSONResponse(status_code=503, content={"status": "unavailable"})
    return {"status": "ok"}


@app.get("/version")
def version() -> dict[str, str]:
    """지금 응답하는 파드가 어떤 이미지(커밋)인지 확인용."""
    return {"version": APP_VERSION}


@app.get("/items")
def list_items(session: SessionDep) -> dict[int, Item]:
    rows = session.scalars(select(ItemRow).order_by(ItemRow.id))
    return {r.id: Item(name=r.name, price=r.price) for r in rows}


@app.post("/items/{item_id}", status_code=201)
def create_item(item_id: int, item: Item, session: SessionDep) -> Item:
    session.add(ItemRow(id=item_id, name=item.name, price=item.price))
    try:
        session.commit()
    except IntegrityError:  # 같은 id (여러 파드가 동시에 넣어도 DB의 기본키가 막음)
        session.rollback()
        raise HTTPException(status_code=409, detail="Item already exists") from None
    return item


@app.get("/items/{item_id}")
def get_item(item_id: int, session: SessionDep) -> Item:
    row = session.get(ItemRow, item_id)
    if row is None:
        raise HTTPException(status_code=404, detail="item not found")
    return Item(name=row.name, price=row.price)


@app.delete("/items/{item_id}", status_code=204)
def delete_item(item_id: int, session: SessionDep) -> None:
    row = session.get(ItemRow, item_id)
    if row is None:
        raise HTTPException(status_code=404, detail="item not found")
    session.delete(row)
    session.commit()
