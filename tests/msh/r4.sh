{ x=5; echo "blk$x"; }
( x=9; echo "sub$x"; exit 3 )
echo "sub-rc=$? outer=$x"
i=0
while [ $i -lt 3 ]; do i=$((i+1)); if [ $i -eq 2 ]; then continue; fi; echo "i$i"; done
echo END
