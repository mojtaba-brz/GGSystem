#property strict
#property script_show_inputs
#include <GGSystem/GGLevels.mqh>

int failures=0;
void Check(const bool condition,const string name)
{
   if(!condition) { failures++; Print("FAIL: ",name); }
   else Print("PASS: ",name);
}
bool Near(const double a,const double b) { return MathAbs(a-b)<1e-8; }

void OnStart()
{
   GGLevels p;
   Check(GGCalculateLevels(3000,15,15,15,0.01,2,p),"default calculation");
   Check(Near(p.buy_entry,2985) && Near(p.buy_sl,2970) && Near(p.buy_tp,3000),"default buy");
   Check(Near(p.sell_entry,3015) && Near(p.sell_sl,3030) && Near(p.sell_tp,3000),"default sell");
   Check(GGCalculateLevels(3000,20,7,9,0.1,2,p),"custom distances");
   Check(Near(p.buy_entry,2980) && Near(p.buy_sl,2971) && Near(p.buy_tp,2987),"custom buy");
   Check(Near(p.sell_entry,3020) && Near(p.sell_sl,3029) && Near(p.sell_tp,3013),"custom sell");
   Check(!GGCalculateLevels(3000,15.03,15,15,0.1,2,p),"reject off-grid distances");
   Check(!GGCalculateLevels(3000,15,0,15,0.01,2,p),"reject zero TP");
   Check(!GGCalculateLevels(20,15,15,15,0.01,2,p),"reject negative SL price");
   Check(GGValidLimit(true,2985,2970,3000,2999.9,3000.1,1),"valid buy");
   Check(GGValidLimit(false,3015,3030,3000,2999.9,3000.1,1),"valid sell");
   Check(!GGValidLimit(true,2985,2970,3000,2984,2984.1,0),"crossed buy");
   Check(!GGValidLimit(false,3015,3030,3000,3016,3016.1,0),"crossed sell");
   Check(!GGValidLimit(false,3015,3030,3000,3014.5,3014.6,1),"minimum market gap");
   Check(!GGValidLimit(true,2985,2984.5,3000,2999.9,3000.1,1),"minimum SL gap");
   PrintFormat("GGLevelsTest: %d failures",failures);
}
