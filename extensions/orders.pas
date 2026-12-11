{ orders -- an example MV Mini extension: one command, ORDERS.POST, that takes stock and
  records an order in one step on the server, so a client needs one round trip and never
  sees half an order.

      args     customer id  FM  item id  FM  quantity
      result   the new order's id
      status   MV_OK; OUT_OF_STOCK (MV_USER + 1); MV_LOCKED when another session holds the
               item for more than two seconds; MV_NOT_FOUND for an unknown item

  Files: STOCK (field 1 = quantity on hand) and ORDERS (1 customer, 2 item, 3 quantity,
  4 date as a day number). }
unit Orders;

{$mode objfpc}{$H+}

interface

uses SysUtils, MvMini, MvExt, ExtUtil;

const
  OUT_OF_STOCK = MV_USER + 1;

function PostOrder(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
procedure Register;

implementation

function PostOrder(Db: TMvDatabase; const Args: string; var Result_: string; var Msg: string): LongInt;
var
  Cust, Item, Stock, OrderId: string;
  Qty, OnHand, St: LongInt;
  Own: Boolean;
begin
  Cust := Extract(Args, 1);
  Item := Extract(Args, 2);
  Qty := ValInt(Extract(Args, 3));
  if (Cust = '') or (Item = '') or (Qty < 1) then
  begin
    Msg := 'ORDERS.POST takes customer, item and a quantity of at least 1';
    Exit(MV_BAD_ARGUMENT);
  end;

  { lock the stock record (waiting up to 2 s for another session), check, take, release }
  St := Db.ReadU('STOCK', Item, Stock, 2000);
  if St <> MV_OK then
  begin
    if St = MV_NOT_FOUND then Db.Unlock('STOCK', Item);
    Msg := Db.LastError;
    Exit(St);
  end;
  OnHand := ValInt(Extract(Stock, 1));
  if OnHand < Qty then
  begin
    Db.Unlock('STOCK', Item);
    Msg := 'only ' + IntToStr(OnHand) + ' of ' + Item + ' in stock';
    Exit(OUT_OF_STOCK);
  end;

  { the order and the stock it takes are stored together or not at all (inside the caller's
    transaction, when it has one) }
  Own := not Db.InTransaction;
  if Own then Db.BeginTransaction;
  St := Db.NextId('ORDERS', OrderId);
  if St = MV_OK then
    St := Db.Write('ORDERS', OrderId, Cust + FM + Item + FM + IntToStr(Qty) + FM + IntToStr(Today));
  if St = MV_OK then
    St := Db.Write('STOCK', Item, Replace(Stock, 1, 0, 0, IntToStr(OnHand - Qty)));   { releases the lock }
  if (St = MV_OK) and Own then St := Db.Commit;
  if St <> MV_OK then
  begin
    Msg := Db.LastError;
    if Own and Db.InTransaction then Db.Rollback;
    Db.Unlock('STOCK', Item);
    Exit(St);
  end;
  Result_ := OrderId;
  Result := MV_OK;
end;

procedure Register;
begin
  RegisterExtension('ORDERS.POST', @PostOrder);
end;

end.
