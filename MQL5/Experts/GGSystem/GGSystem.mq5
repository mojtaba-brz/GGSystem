#property copyright "GGSystem"
#property version   "1.00"
#property strict
#property description "Daily open XAUUSD mean-reversion limit orders"
#include <GGSystem/GGLevels.mqh>
#include <Trade/Trade.mqh>

input double InpEntryDistance = 15.0; // USD price distance from D1 open
input double InpTakeProfit    = 15.0; // USD price distance from entry
input double InpStopLoss      = 15.0; // USD price distance from entry
input double InpLots          = 0.01;
input ulong  InpMagic         = 26001223;
input bool   InpTradeCurrentDayOnStart = false;
input int    InpRetrySeconds  = 30;
input ulong  InpCloseDeviationPoints = 20; // market-close deviation
input int    InpCloseBeforeSessionEndMinutes = 5;

datetime g_day=0, g_next_attempt=0;
bool g_eligible=false, g_buy_done=false, g_sell_done=false;
bool g_live=false;
string g_key="";
GGLevels g_levels;
bool g_levels_ok=false;
datetime g_tp_time=0, g_sl_time=0, g_history_from=0, g_cutoff=0;
bool g_eod_locked=false;
bool g_cleanup=false;
CTrade g_trade;

bool ValidVolume()
{
   double minv=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   double maxv=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MAX);
   double step=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_STEP);
   if(!MathIsValidNumber(InpLots) || step<=0 || InpLots<minv-1e-9 || InpLots>maxv+1e-9)
      return false;
   return MathAbs(InpLots/step-MathRound(InpLots/step))<1e-7;
}

uint HashString(const string value)
{
   uint h=2166136261;
   for(int i=0;i<StringLen(value);i++)
      h=(h^(uint)StringGetCharacter(value,i))*16777619;
   return h;
}

string StateKey(const string suffix) { return g_key+"."+suffix; }

bool Marked(const string suffix,const datetime day)
{
   if(!g_live) return false;
   double value=0;
   return GlobalVariableGet(StateKey(suffix),value) && (datetime)value==day;
}

bool Mark(const string suffix,const datetime day)
{
   if(!g_live) return true;
   ResetLastError();
   if(GlobalVariableSet(StateKey(suffix),(double)day)==0)
   {
      PrintFormat("Unable to persist %s; error=%d",suffix,GetLastError());
      return false;
   }
   GlobalVariablesFlush();
   return true;
}

bool Unmark(const string suffix)
{
   if(!g_live) return true;
   if(!GlobalVariableDel(StateKey(suffix)))
   {
      PrintFormat("Unable to clear %s; suppressing retries",suffix);
      return false;
   }
   GlobalVariablesFlush();
   return true;
}

int OnInit()
{
   if(SymbolInfoString(_Symbol,SYMBOL_CURRENCY_BASE)!="XAU" ||
      SymbolInfoString(_Symbol,SYMBOL_CURRENCY_PROFIT)!="USD")
   {
      Print("Attach GGSystem to your broker's XAUUSD symbol.");
      return INIT_FAILED;
   }
   if(AccountInfoInteger(ACCOUNT_MARGIN_MODE)!=ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
   {
      Print("GGSystem requires a hedging account for independent long/short SL and TP.");
      return INIT_FAILED;
   }
   if(!MathIsValidNumber(InpEntryDistance) || !MathIsValidNumber(InpTakeProfit) ||
      !MathIsValidNumber(InpStopLoss) || InpEntryDistance<=0 || InpTakeProfit<=0 ||
      InpStopLoss<=0 || InpMagic==0 || InpRetrySeconds<1 ||
      InpCloseBeforeSessionEndMinutes<1 || InpCloseBeforeSessionEndMinutes>=1440 || !ValidVolume())
   {
      Print("Invalid distance, volume, magic or retry interval.");
      return INIT_PARAMETERS_INCORRECT;
   }
   long modes=SymbolInfoInteger(_Symbol,SYMBOL_ORDER_MODE);
   if((modes & SYMBOL_ORDER_LIMIT)==0 || (modes & SYMBOL_ORDER_SL)==0 ||
      (modes & SYMBOL_ORDER_TP)==0)
   {
      Print("Broker symbol does not support limit orders with SL and TP.");
      return INIT_FAILED;
   }
   g_live=!(bool)MQLInfoInteger(MQL_TESTER);
   g_key=StringFormat("GG.%I64d.%I64u.%08X",
                      AccountInfoInteger(ACCOUNT_LOGIN),InpMagic,
                      HashString(AccountInfoString(ACCOUNT_SERVER)+"|"+_Symbol));
   if(g_live)
   {
      double value=0;
      if(GlobalVariableGet(StateKey("tp"),value)) g_tp_time=(datetime)value;
      if(GlobalVariableGet(StateKey("sl"),value)) g_sl_time=(datetime)value;
      g_cleanup=GlobalVariableCheck(StateKey("cleanup"));
   }
   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints(InpCloseDeviationPoints);
   g_trade.SetAsyncMode(false);
   if(!EventSetTimer(1))
   {
      Print("Cannot create cleanup timer.");
      return INIT_FAILED;
   }
   Print("GGSystem initialized. Waiting for broker D1 data.");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
}

bool IsLimit(const ENUM_ORDER_TYPE type)
{
   return type==ORDER_TYPE_BUY_LIMIT || type==ORDER_TYPE_SELL_LIMIT;
}

bool RemoveOldOrder(const ulong ticket)
{
   MqlTradeRequest req={};
   MqlTradeResult res={};
   req.action=TRADE_ACTION_REMOVE;
   req.order=ticket;
   req.symbol=_Symbol;
   req.magic=InpMagic;
   ResetLastError();
   if(!OrderSend(req,res) || res.retcode!=TRADE_RETCODE_DONE)
   {
      PrintFormat("Cannot remove stale pending order %I64u: %u %s (error %d)",
                  ticket,res.retcode,res.comment,GetLastError());
      return false;
   }
   return true;
}

// Match only confirmed broker TP/SL exit deals belonging to this EA.
bool IsOwnExit(const ulong deal,const ENUM_DEAL_REASON reason)
{
   if(deal==0) return false;
   ENUM_DEAL_ENTRY entry=(ENUM_DEAL_ENTRY)HistoryDealGetInteger(deal,DEAL_ENTRY);
   return HistoryDealGetString(deal,DEAL_SYMBOL)==_Symbol &&
          (ulong)HistoryDealGetInteger(deal,DEAL_MAGIC)==InpMagic &&
          (ENUM_DEAL_REASON)HistoryDealGetInteger(deal,DEAL_REASON)==reason &&
          (entry==DEAL_ENTRY_OUT || entry==DEAL_ENTRY_OUT_BY);
}

void LockForTP(const datetime when)
{
   if(when<=0) return;
   if(when>g_tp_time) g_tp_time=when;
   g_cleanup=true;
   // Persist both the outstanding cleanup and the TP time; history is a fallback.
   Mark("cleanup",g_tp_time);
   Mark("tp",g_tp_time);
   PrintFormat("TP executed at %s: closing GGSystem exposure.",TimeToString(when,TIME_DATE|TIME_SECONDS));
}

bool TPLocked()
{
   return g_day>0 && g_tp_time>=g_day;
}

void LockForSL(const datetime when)
{
   if(when<=g_sl_time) return;
   g_sl_time=when;
   Mark("sl",g_sl_time);
   PrintFormat("SL executed at %s: cancelling remaining GGSystem pending orders.",
               TimeToString(when,TIME_DATE|TIME_SECONDS));
}

bool SLLocked()
{
   return g_day>0 && g_sl_time>=g_day;
}

// Pending orders only: SL must not close an already-open opposite position.
bool CancelPending()
{
   bool clean=true;
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      ulong ticket=OrderGetTicket(i);
      if(ticket==0) { clean=false; continue; }
      if(OrderGetString(ORDER_SYMBOL)!=_Symbol ||
         (ulong)OrderGetInteger(ORDER_MAGIC)!=InpMagic) continue;
      if(!RemoveOldOrder(ticket)) clean=false;
   }
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      ulong ticket=OrderGetTicket(i);
      if(ticket==0 || (OrderGetString(ORDER_SYMBOL)==_Symbol &&
         (ulong)OrderGetInteger(ORDER_MAGIC)==InpMagic)) clean=false;
   }
   return clean;
}

// Cancel pending orders before closing positions. Retry any residual exposure.
void Flatten()
{
   bool clean=CancelPending();
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0) { clean=false; continue; }
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC)!=InpMagic) continue;
      if(!g_trade.SetTypeFillingBySymbol(_Symbol))
      {
         clean=false;
         continue;
      }
      bool sent=g_trade.PositionClose(ticket,InpCloseDeviationPoints);
      uint code=g_trade.ResultRetcode();
      if(!sent || code!=TRADE_RETCODE_DONE)
      {
         PrintFormat("Close position %I64u: %u %s",ticket,code,g_trade.ResultRetcodeDescription());
         clean=false;
      }
   }
   // Re-read live state; a fill can race a cancellation or a partial close.
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      ulong ticket=OrderGetTicket(i);
      if(ticket==0 || (OrderGetString(ORDER_SYMBOL)==_Symbol &&
         (ulong)OrderGetInteger(ORDER_MAGIC)==InpMagic)) clean=false;
   }
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0 || (PositionGetString(POSITION_SYMBOL)==_Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC)==InpMagic)) clean=false;
   }
   if(clean && g_cleanup)
   {
      if(!g_live || !GlobalVariableCheck(StateKey("cleanup")) || Unmark("cleanup"))
         g_cleanup=false;
   }
}

// Recover TP and SL exits missed during a disconnect or restart.
bool RecoverExits(const datetime now)
{
   if(!HistorySelect(g_history_from>0?g_history_from:g_day,now)) return false;
   datetime latest_tp=0, latest_sl=0;
   for(int i=HistoryDealsTotal()-1;i>=0;i--)
   {
      ulong deal=HistoryDealGetTicket(i);
      if(deal==0) return false;
      datetime when=(datetime)HistoryDealGetInteger(deal,DEAL_TIME);
      if(when>latest_tp && IsOwnExit(deal,DEAL_REASON_TP)) latest_tp=when;
      if(when>latest_sl && IsOwnExit(deal,DEAL_REASON_SL)) latest_sl=when;
   }
   if(latest_tp>g_tp_time) LockForTP(latest_tp);
   if(latest_sl>g_sl_time) LockForSL(latest_sl);
   return true;
}

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,const MqlTradeResult &result)
{
   if(trans.type!=TRADE_TRANSACTION_DEAL_ADD || trans.deal==0) return;
   if(!HistoryDealSelect(trans.deal)) return;
   datetime when=(datetime)HistoryDealGetInteger(trans.deal,DEAL_TIME);
   if(when<=0) return;
   if(IsOwnExit(trans.deal,DEAL_REASON_TP))
   {
      LockForTP(when);
      Flatten();
   }
   else if(IsOwnExit(trans.deal,DEAL_REASON_SL))
   {
      LockForSL(when);
      datetime current=iTime(_Symbol,PERIOD_D1,0);
      if(current<g_day) current=g_day;
      // Do not cancel today's orders for a delayed prior-day SL notification.
      if(current>0 && when>=current) CancelPending();
   }
}

// Find the final tradable instant within this D1 day, including sessions
// that started on the previous calendar date and cross midnight.
datetime DailyCutoff(const datetime day)
{
   MqlDateTime date={};
   if(!TimeToStruct(day,date)) return 0;
   date.hour=0; date.min=0; date.sec=0;
   datetime midnight=StructToTime(date);
   datetime boundary=day+PeriodSeconds(PERIOD_D1);
   datetime latest=0;
   for(int offset=-1;offset<=1;offset++)
   {
      datetime base=midnight+offset*86400;
      if(base>=boundary) continue;
      MqlDateTime session_date={};
      if(!TimeToStruct(base,session_date)) return 0;
      for(uint index=0;index<128;index++)
      {
         datetime from=0,to=0;
         if(!SymbolInfoSessionTrade(_Symbol,(ENUM_DAY_OF_WEEK)session_date.day_of_week,index,from,to))
            break;
         long start=(long)from,end=(long)to;
         if(start<0 || start>=86400 || end<0 || end>172800) continue;
         if(end<=start) end+=86400;
         datetime begin=base+start, finish=base+end;
         if(begin<day) begin=day;
         if(finish>boundary) finish=boundary;
         if(finish>begin && finish>latest) latest=finish;
      }
   }
   if(latest==0) return 0;
   datetime cutoff=latest-InpCloseBeforeSessionEndMinutes*60;
   return cutoff>day?cutoff:day;
}

void RequestCleanup(const datetime when)
{
   g_cleanup=true;
   Mark("cleanup",when);
}

bool PastCutoff(const datetime now)
{
   if(g_day==0 || now<=0) return false;
   if(g_cutoff==0) g_cutoff=DailyCutoff(g_day);
   if(!g_eod_locked && ((g_cutoff>0 && now>=g_cutoff) ||
                         now>=g_day+PeriodSeconds(PERIOD_D1)))
   {
      g_eod_locked=true;
      Mark("eod",g_day);
      RequestCleanup(now);
      Print("Daily cutoff reached; closing all GGSystem exposure.");
   }
   return g_eod_locked;
}

// When the terminal missed the cutoff, old exposure must be removed before
// allowing the next day's orders. Never mix a new pair with old exposure.
bool HasOldExposure()
{
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      ulong ticket=OrderGetTicket(i);
      if(ticket==0) return true;
      if(OrderGetString(ORDER_SYMBOL)==_Symbol &&
         (ulong)OrderGetInteger(ORDER_MAGIC)==InpMagic &&
         (datetime)OrderGetInteger(ORDER_TIME_SETUP)<g_day) return true;
   }
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0) return true;
      if(PositionGetString(POSITION_SYMBOL)==_Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC)==InpMagic &&
         (datetime)PositionGetInteger(POSITION_TIME)<g_day) return true;
   }
   return false;
}

datetime BrokerNow()
{
   return g_live?TimeTradeServer():TimeCurrent();
}

void OnTimer()
{
   datetime now=BrokerNow();
   // If attached/restarted with no fresh tick, recover the latest known day
   // solely for cleanup; never submit an entry from this timer.
   if(g_day==0)
   {
      datetime last=iTime(_Symbol,PERIOD_D1,0);
      if(last>0 && now>=last)
      {
         if(now>=last+PeriodSeconds(PERIOD_D1) ||
            (DailyCutoff(last)>0 && now>=DailyCutoff(last)) ||
            Marked("eod",last) || g_tp_time>=last)
            Flatten();
         else if(g_sl_time>=last) CancelPending();
      }
   }
   bool end=PastCutoff(now);
   if(g_cleanup || TPLocked() || end) Flatten();
   else if(SLLocked()) CancelPending();
}

void Seen(const ENUM_ORDER_TYPE type)
{
   if(type==ORDER_TYPE_BUY_LIMIT) g_buy_done=true;
   if(type==ORDER_TYPE_SELL_LIMIT) g_sell_done=true;
   g_eligible=true;
}

// Current and historical orders are authoritative even after a terminal restart.
// Never replace a filled, expired or manually cancelled daily order.
bool Reconcile(const datetime now)
{
   bool clean=true;
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      ulong ticket=OrderGetTicket(i);
      if(ticket==0) { clean=false; continue; }
      if(OrderGetString(ORDER_SYMBOL)!=_Symbol ||
         (ulong)OrderGetInteger(ORDER_MAGIC)!=InpMagic) continue;
      ENUM_ORDER_TYPE type=(ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
      if(!IsLimit(type)) continue;
      datetime setup=(datetime)OrderGetInteger(ORDER_TIME_SETUP);
      if(setup<=0) { clean=false; continue; }
      if(setup<g_day)
      {
         if(!RemoveOldOrder(ticket)) clean=false;
      }
      else Seen(type);
   }

   if(!HistorySelect(g_day,now))
   {
      PrintFormat("Order history unavailable; no new orders (error %d)",GetLastError());
      return false;
   }
   int count=HistoryOrdersTotal();
   for(int i=0;i<count;i++)
   {
      ulong ticket=HistoryOrderGetTicket(i);
      if(ticket==0) return false;
      if(HistoryOrderGetString(ticket,ORDER_SYMBOL)!=_Symbol ||
         (ulong)HistoryOrderGetInteger(ticket,ORDER_MAGIC)!=InpMagic ||
         (datetime)HistoryOrderGetInteger(ticket,ORDER_TIME_SETUP)<g_day)
         continue;
      ENUM_ORDER_TYPE type=(ENUM_ORDER_TYPE)HistoryOrderGetInteger(ticket,ORDER_TYPE);
      ENUM_ORDER_STATE state=(ENUM_ORDER_STATE)HistoryOrderGetInteger(ticket,ORDER_STATE);
      if(IsLimit(type) && state!=ORDER_STATE_REJECTED) Seen(type);
   }
   return clean;
}

// Prefer server-side expiration. Do not silently leave a GTC entry overnight.
bool Expiration(const datetime now,ENUM_ORDER_TYPE_TIME &mode,datetime &expires)
{
   long allowed=SymbolInfoInteger(_Symbol,SYMBOL_EXPIRATION_MODE);
   expires=0;
   if(g_cutoff<=now) return false;
   if((allowed & SYMBOL_EXPIRATION_SPECIFIED)!=0)
   {
      mode=ORDER_TIME_SPECIFIED;
      expires=g_cutoff;
      return true;
   }
   if((allowed & SYMBOL_EXPIRATION_DAY)!=0)
   {
      mode=ORDER_TIME_DAY;
      return true;
   }
   MqlDateTime date={};
   if(!TimeToStruct(g_day,date)) return false;
   date.hour=23; date.min=59; date.sec=59;
   expires=StructToTime(date);
   if(expires<=now) return false;
   if((allowed & SYMBOL_EXPIRATION_SPECIFIED_DAY)!=0)
   {
      mode=ORDER_TIME_SPECIFIED_DAY;
      return true;
   }
   Print("Broker has no supported day-bound order expiration; not placing orders.");
   return false;
}

bool Uncertain(const uint code)
{
   return code==0 || code==TRADE_RETCODE_TIMEOUT || code==TRADE_RETCODE_CONNECTION ||
          code==TRADE_RETCODE_ERROR || code==TRADE_RETCODE_LOCKED;
}

// Returns true if this side must not be submitted again today.
bool Place(const bool buy,const MqlTick &tick)
{
   datetime now=BrokerNow();
   if(now<=0 || PastCutoff(now) || g_cleanup || TPLocked() || SLLocked() || g_cutoff==0)
      return false;
   double entry=buy?g_levels.buy_entry:g_levels.sell_entry;
   double sl=buy?g_levels.buy_sl:g_levels.sell_sl;
   double tp=buy?g_levels.buy_tp:g_levels.sell_tp;
   const double gap=(double)SymbolInfoInteger(_Symbol,SYMBOL_TRADE_STOPS_LEVEL)*_Point;
   if(!GGValidLimit(buy,entry,sl,tp,tick.bid,tick.ask,gap))
   {
      PrintFormat("%s limit unavailable at original level %.8f; will retry without moving it.",
                  buy?"Buy":"Sell",entry);
      return false;
   }

   ENUM_ORDER_TYPE_TIME mode=ORDER_TIME_DAY;
   datetime expires=0;
   if(!Expiration(now,mode,expires)) return false;
   MqlTradeRequest req={};
   MqlTradeCheckResult check={};
   MqlTradeResult res={};
   req.action=TRADE_ACTION_PENDING;
   req.symbol=_Symbol;
   req.magic=InpMagic;
   req.volume=InpLots;
   req.type=buy?ORDER_TYPE_BUY_LIMIT:ORDER_TYPE_SELL_LIMIT;
   req.price=entry;
   req.sl=sl;
   req.tp=tp;
   req.type_filling=ORDER_FILLING_RETURN;
   req.type_time=mode;
   req.expiration=expires;
   req.comment=buy?"GG daily buy":"GG daily sell";

   if(!OrderCheck(req,check))
   {
      PrintFormat("%s order check failed: %u %s",req.comment,check.retcode,check.comment);
      return false;
   }
   // Persist intent before sending. A crash or uncertain reply suppresses re-submission.
   string side=buy?"buy":"sell";
   if(!Mark(side,g_day)) return false;
   ResetLastError();
   bool sent=OrderSend(req,res);
   if(sent && (res.retcode==TRADE_RETCODE_PLACED || res.retcode==TRADE_RETCODE_DONE ||
               res.retcode==TRADE_RETCODE_DONE_PARTIAL))
   {
      PrintFormat("%s accepted: ticket=%I64u entry=%.8f SL=%.8f TP=%.8f lots=%.4f",
                  req.comment,res.order,entry,sl,tp,InpLots);
      return true;
   }
   PrintFormat("%s send result: %u %s (error %d)",req.comment,res.retcode,res.comment,GetLastError());
   if(Uncertain(res.retcode) || res.order!=0)
   {
      Print("Ambiguous submission; suppressing duplicate attempts for this side today.");
      return true;
   }
   return !Unmark(side); // retry only after an unambiguous rejection
}

void OnTick()
{
   MqlTick tick={};
   MqlRates daily[1];
   if(!SymbolInfoTick(_Symbol,tick) || CopyRates(_Symbol,PERIOD_D1,0,1,daily)!=1 ||
      daily[0].time<=0 || daily[0].open<=0 || tick.time<daily[0].time ||
      tick.time>=daily[0].time+PeriodSeconds(PERIOD_D1))
      return;
   if(daily[0].time!=g_day)
   {
      if(daily[0].time<g_day) return; // do not roll back on stale series data
      bool rollover=(g_day!=0);
      datetime previous=g_day;
      if(!rollover && g_live)
      {
         double value=0;
         if(GlobalVariableGet(StateKey("day"),value)) previous=(datetime)value;
      }
      g_day=daily[0].time;
      g_eod_locked=Marked("eod",g_day);
      g_cutoff=DailyCutoff(g_day);
      if(HasOldExposure()) RequestCleanup(tick.time);
      g_history_from=(previous>0 && previous<g_day)?previous:g_day;
      g_next_attempt=0;
      g_buy_done=Marked("buy",g_day);
      g_sell_done=Marked("sell",g_day);
      g_eligible=rollover || InpTradeCurrentDayOnStart || daily[0].tick_volume==1 ||
                 Marked("day",g_day) || g_buy_done || g_sell_done;
      g_levels_ok=GGCalculateLevels(daily[0].open,InpEntryDistance,InpTakeProfit,InpStopLoss,
                                    SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE),_Digits,g_levels);
      PrintFormat("D1 %s open=%.8f eligible=%s levels=%s",
                  TimeToString(g_day,TIME_DATE|TIME_MINUTES),daily[0].open,
                  g_eligible?"yes":"no",g_levels_ok?"valid":"invalid tick grid");
   }
   bool end=PastCutoff(BrokerNow());
   if(g_cleanup || TPLocked() || end) { Flatten(); return; }
   if(SLLocked()) CancelPending(); // keep retrying while still checking for a later TP
   if(tick.time<g_next_attempt) return;
   g_next_attempt=tick.time+InpRetrySeconds;
   if(!RecoverExits(tick.time)) return;
   if(g_cleanup || TPLocked()) { Flatten(); return; }
   if(SLLocked()) { CancelPending(); return; }
   if(g_cutoff==0) return; // unavailable session schedule: fail closed
   if(!Reconcile(tick.time) || !g_eligible || !g_levels_ok) return;
   if(g_buy_done && g_sell_done) return;
   if(!Mark("day",g_day)) return;
   if(!g_sell_done) g_sell_done=Place(false,tick);
   if(!g_buy_done)
   {
      // A sell TP or SL can execute during the first submission.
      if(!RecoverExits(TimeCurrent())) return;
      if(g_cleanup || TPLocked() || PastCutoff(BrokerNow())) { Flatten(); return; }
      if(SLLocked()) { CancelPending(); return; }
      g_buy_done=Place(true,tick);
   }
}
