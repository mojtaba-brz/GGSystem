#ifndef GG_LEVELS_MQH
#define GG_LEVELS_MQH

struct GGLevels
{
   double buy_entry, buy_sl, buy_tp;
   double sell_entry, sell_sl, sell_tp;
};

// Never silently change a requested distance to fit the broker tick grid.
bool GGGridPrice(const double value,const double tick_size,const int digits,double &out)
{
   if(!MathIsValidNumber(value) || !MathIsValidNumber(tick_size) ||
      value<=0 || tick_size<=0 || digits<0 || digits>8)
      return false;
   out=NormalizeDouble(MathRound(value/tick_size)*tick_size,digits);
   return out>0 && MathAbs(out-value)<=MathMax(1e-8,tick_size*1e-6);
}

bool GGCalculateLevels(const double open,const double distance,const double tp,
                       const double sl,const double tick_size,const int digits,GGLevels &p)
{
   if(!MathIsValidNumber(open) || !MathIsValidNumber(distance) ||
      !MathIsValidNumber(tp) || !MathIsValidNumber(sl) ||
      open<=0 || distance<=0 || tp<=0 || sl<=0)
      return false;
   return GGGridPrice(open-distance,tick_size,digits,p.buy_entry) &&
          GGGridPrice(open-distance-sl,tick_size,digits,p.buy_sl) &&
          GGGridPrice(open-distance+tp,tick_size,digits,p.buy_tp) &&
          GGGridPrice(open+distance,tick_size,digits,p.sell_entry) &&
          GGGridPrice(open+distance+sl,tick_size,digits,p.sell_sl) &&
          GGGridPrice(open+distance-tp,tick_size,digits,p.sell_tp) &&
          p.buy_sl<p.buy_entry && p.buy_entry<p.buy_tp &&
          p.sell_tp<p.sell_entry && p.sell_entry<p.sell_sl;
}

bool GGValidLimit(const bool buy,const double entry,const double sl,const double tp,
                  const double bid,const double ask,const double min_gap)
{
   if(bid<=0 || ask<bid || min_gap<0) return false;
   const double eps=1e-8;
   if(buy)
      return entry<ask && ask-entry+eps>=min_gap &&
             sl<entry && tp>entry && entry-sl+eps>=min_gap && tp-entry+eps>=min_gap;
   return entry>bid && entry-bid+eps>=min_gap &&
          sl>entry && tp<entry && sl-entry+eps>=min_gap && entry-tp+eps>=min_gap;
}
#endif
