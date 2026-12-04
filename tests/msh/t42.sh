echo M0
p="$(command -v "$0")"
echo "M1p=[$p]"
IsError()
{
	echo "Mi-arg1=[$1]"
	[ "$1" -ne 126 ] && [ $1 -ne 127 ]
}
Run()
{
	echo "Mr-enter n=$#"
	"$@"
	ret=$?
	echo "Mr-ret=$ret"
	IsError "$ret"
	echo "Mr-exit=$?"
}
Run ${PAGER:-pager} "$@" || echo "Mo-after-1"
echo M9
